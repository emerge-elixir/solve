defmodule Solve.Runtime.Manager do
  @moduledoc false

  alias Solve.{ControllerSpec, Update}
  alias Solve.Runtime.{Items, Restarts, Sender, Stream, Subscriptions, Turn, Worker}

  def partition(graph, name, owners, options) do
    spec = Map.fetch!(graph.controller_specs_by_name, name)

    spec =
      if spec.params == (&ControllerSpec.default_params/1), do: %{spec | params: true}, else: spec

    Code.ensure_loaded!(spec.module)
    events = spec.module.__events__()

    publishers =
      for key <- spec.dependencies,
          graph.controller_specs_by_name[key].variant == :singleton,
          into: %{},
          do: {key, nil}

    %{
      app_params: options.app_params,
      publisher_threshold: options.publisher_threshold,
      sender: nil,
      restart_timer: nil,
      restart_history: %{},
      generation: 0,
      subscriber_targets: %{},
      subscriber_monitors: %{},
      subscribers: %{},
      targets: %{},
      name: name,
      spec: spec,
      events: events,
      publishers: publishers,
      upstream: Map.take(owners, spec.dependencies),
      singleton_keys: Turn.singleton_keys(spec),
      routes: Enum.map(graph.dependents_map[name], &Map.fetch!(owners, &1)),
      inputs: %{},
      rows: %{},
      markers: %{},
      desired: %{},
      deps: %{},
      edits: %{},
      stale_filters: %{},
      versions: %{},
      phase: :installed,
      workers: %{},
      ready: false
    }
  end

  def handle_call({:install, token, partition}, {app, _}, %{app: app, token: token} = s) do
    {:reply, :ok, Stream.install(Map.merge(s, partition))}
  end

  # Only an initializer that won the race with its deadline can publish.
  # Bind downstream receivers before releasing the worker with its audience.
  def handle_call(
        {:initialized, token, gen},
        {pid, _},
        %{token: token, phase: {:starting, pid, attempt, gen, timer}} = s
      ) do
    Stream.wire(s.routes, token, self(), s.name, {:publisher, pid, gen})
    audience = Map.get(s.subscribers, s.name, MapSet.new())
    target = %{pid: pid, params: s.desired[s.name].params}

    s = %{
      s
      | targets: %{s.name => target},
        generation: gen,
        phase: {:opening, pid, attempt, timer}
    }

    {:reply, {s.routes, audience}, s}
  end

  # A local diagnostic fence, used only after upstream senders are fenced.
  def handle_call(:await_inputs, _, %{workers: workers} = s) when map_size(workers) == 0,
    do: {:reply, :ok, s}

  def handle_call(:await_inputs, from, s) do
    ref = make_ref()
    for {pid, _} <- s.workers, do: GenServer.cast(pid, {:input_fence, ref})
    {:noreply, %{s | phase: {:fence, s.workers, ref, from}}}
  end

  def handle_call(msg, from, s), do: Subscriptions.handle_call(msg, from, s)

  def handle_cast({:dispatch, target, event, payload}, s),
    do: dispatch(s, target, event, payload)

  def handle_cast(_, s), do: {:noreply, s}

  def handle_info({:boot, token}, %{token: token, phase: :installed} = s) do
    s = %{s | phase: :idle}
    if s.spec.dependencies == [], do: begin_turn(s), else: {:noreply, s}
  end

  # The worker sends a value directly, the collection manager sends its
  # position in the membership stream. Either half may arrive first.
  def handle_info(
        {:row, token, source, pid, version, value},
        %{token: token, upstream: upstream} = s
      )
      when is_map_key(upstream, source) do
    s = put_in(s.rows[{pid, version}], value)

    case s.markers[source] do
      %Update{exposed_state: {:row, _, ^pid, ^version}} = u ->
        accept(%{s | markers: Map.delete(s.markers, source)}, source, u)

      _ ->
        {:noreply, s}
    end
  end

  # Admission shares the data lane, so it cannot jump queued revisions while
  # this manager is waiting for another seed or replacing its own worker.
  def handle_info(
        {:wire, token, from, source, {:publisher, pid, gen}},
        %{token: token, upstream: upstream, publishers: publishers} = s
      )
      when :erlang.map_get(source, upstream) == from and is_map_key(publishers, source) and
             is_pid(pid) and is_integer(gen) and gen > 0 do
    {_, old} = publishers[source] || {nil, 0}
    if gen > old, do: {:noreply, put_in(s.publishers[source], {pid, gen})}, else: {:noreply, s}
  end

  def handle_info(
        {:wire, token, from, source, %Update{app: app, controller_name: source} = u},
        %{token: token, app: app, upstream: upstream} = s
      )
      when :erlang.map_get(source, upstream) == from do
    previous = s.inputs[source]

    if Update.newer?(u.version, previous && previous.version) do
      receive_input(s, source, u)
    else
      {:noreply, s}
    end
  end

  def handle_info({:initial, pid, %Update{pid: pid, app: app} = u}, %{app: app, stream: _} = s) do
    {:noreply, Items.initial(s, u)}
  end

  def handle_info(
        {:opened, token, pid},
        %{token: token, phase: {:opening, pid, _, timer}} = s
      ) do
    Process.cancel_timer(timer)
    {:noreply, s} = finish(Stream.ready(s))
    {:noreply, Sender.promote(s)}
  end

  def handle_info({:input_fence, pid, ref}, %{phase: {:fence, pending, ref, from}} = s)
      when is_map_key(pending, pid) do
    if map_size(pending) == 1 do
      GenServer.reply(from, :ok)
      finish(s)
    else
      {:noreply, %{s | phase: {:fence, Map.delete(pending, pid), ref, from}}}
    end
  end

  def handle_info({:solve_event, action}, s), do: lookup(s, action, %{})
  def handle_info({:solve_event, action, arg}, s), do: lookup(s, action, arg)
  def handle_info({:solve_event, action, arg, payload}, s), do: lookup(s, action, {arg, payload})

  def handle_info({:timeout, pid, kind}, %{stream: _} = s),
    do: {:noreply, Items.timeout(s, pid, kind)}

  def handle_info({:timeout, pid}, %{phase: {:starting, pid, attempt, gen, _}} = s) do
    Process.exit(pid, :kill)
    {:noreply, %{s | generation: gen, phase: {:expired, pid, attempt}}}
  end

  def handle_info({:timeout, pid}, %{phase: {:opening, pid, attempt, _}} = s) do
    Process.exit(pid, :kill)
    {:noreply, %{s | phase: {:expired, pid, attempt}}}
  end

  def handle_info({:timeout, pid}, %{phase: {:stopping, pid, _, _}} = s) do
    Process.exit(pid, :kill)
    {:noreply, s}
  end

  def handle_info({:timeout, _}, s), do: {:noreply, s}

  def handle_info(
        {:publication, token, %Update{app: app} = u},
        %{token: token, app: app, stream: _} = s
      ),
      do: {:noreply, Items.published(s, u)}

  def handle_info(
        {:EXIT, pid, {:shutdown, token}},
        %{sender: pid, token: token, phase: {:draining, reason, planned}} = s
      )
      when is_pid(pid),
      do: stopped(%{s | sender: nil}, reason, planned)

  def handle_info({:EXIT, pid, reason}, %{sender: pid, phase: {:draining, _, _}} = s)
      when is_pid(pid),
      do: stopped(%{s | sender: nil}, {:sender_exit, reason}, false)

  # Never silently switch back to direct sends past a lost queue. End only
  # the affected lifetime, including when a planned retirement was racing it.
  def handle_info({:EXIT, pid, reason}, %{sender: pid} = s) when is_pid(pid) do
    case s.phase do
      {:fence, _, _, from} -> GenServer.reply(from, {:error, {:sender_exit, reason}})
      {:stopping, _, _, timer} -> Process.cancel_timer(timer)
      _ -> :ok
    end

    for {worker, _} <- s.workers, do: Process.exit(worker, :kill)
    {:noreply, %{unroute(s) | sender: nil, phase: {:sender_exit, reason}}}
  end

  def handle_info({:EXIT, pid, reason}, %{stream: _, workers: workers} = s)
      when is_map_key(workers, pid) do
    with {:ok, next} <- Items.exited(s, pid, reason) do
      item_exit(next, pid, workers)
    end
  end

  def handle_info({:EXIT, pid, reason}, %{workers: workers} = s) when is_map_key(workers, pid),
    do: exited(pid, reason, %{s | workers: Map.delete(workers, pid)})

  def handle_info({:DOWN, ref, :process, pid, _}, s) when is_reference(ref) and is_pid(pid),
    do: {:noreply, Subscriptions.down(pid, ref, s)}

  def handle_info(:prune_restart_history, s), do: {:noreply, Restarts.prune(s)}
  def handle_info(_, s), do: {:noreply, s}

  def terminate(_, s) do
    if pid = Map.get(s, :sender), do: Process.exit(pid, :kill)
    for {pid, _} <- Map.get(s, :workers, %{}), do: Process.exit(pid, :kill)
    :ok
  end

  defp receive_input(%{publishers: publishers} = s, source, %Update{kind: :collection} = u)
       when not is_map_key(publishers, source) do
    apply_input(s, source, u)
  end

  defp receive_input(s, source, %Update{kind: :item, pid: pid, version: {gen, _}} = u)
       when is_pid(pid) do
    case s.publishers do
      %{^source => {^pid, ^gen}} -> apply_input(s, source, u)
      _ -> {:noreply, s}
    end
  end

  defp receive_input(
         s,
         source,
         %Update{kind: :item, pid: nil, version: {gen, 0}, exposed_state: nil} = u
       ) do
    case s.publishers do
      %{^source => nil} ->
        apply_input(s, source, u)

      %{^source => {_, old}} when gen > old ->
        apply_input(put_in(s.publishers[source], {nil, gen}), source, u)

      _ ->
        {:noreply, s}
    end
  end

  defp receive_input(s, _, _), do: {:noreply, s}

  defp apply_input(
         %{rows: rows} = s,
         source,
         %Update{kind: :collection, exposed_state: {:row, _, pid, version}} = u
       )
       when not is_map_key(rows, {pid, version}),
       do: {:noreply, put_in(s.markers[source], u)}

  # Only after the complete first turn has resolved can an accepted wire
  # replace a source's bindings without rebuilding the other inputs.
  defp apply_input(%{ready: true, singleton_keys: keys} = s, source, %Update{kind: :item} = u)
       when is_map_key(keys, source) do
    apply_plan(s, Turn.plan(s, Map.fetch!(keys, source), u))
  end

  defp apply_input(s, source, u), do: accept(s, source, u)

  defp accept(s, source, u) do
    s = Stream.materialize(s, source, u)
    if map_size(s.inputs) == map_size(s.upstream), do: begin_turn(s), else: {:noreply, s}
  end

  defp begin_turn(s), do: apply_plan(s, Turn.plan(s))

  defp apply_plan(s, {:error, reason}), do: {:stop, reason, s}

  defp apply_plan(s, {:ok, %{stream: _} = next, changes}),
    do: {:noreply, Items.turn(next, changes, s)}

  defp apply_plan(_, {:ok, s, :off}), do: finish(s)
  defp apply_plan(_, {:ok, s, :start}), do: start(s, 1)
  defp apply_plan(_, {:ok, s, :retire}), do: retire(s)

  defp apply_plan(_, {:ok, s, {:retain, pid, message}}) do
    if message, do: GenServer.cast(pid, message)
    finish(s)
  end

  # A retiring worker exits before any diagnostic fence behind :retire.
  # Include a new PID if an outstanding initializer had to be retried.
  defp item_exit(%{phase: {:fence, _, ref, _}, workers: workers} = s, pid, before)
       when map_size(workers) < map_size(before),
       do: handle_info({:input_fence, pid, ref}, s)

  defp item_exit(%{phase: {:fence, pending, ref, from}} = s, pid, before) do
    pending =
      Enum.reduce(s.workers, pending, fn {worker, _}, acc ->
        if is_map_key(before, worker) do
          acc
        else
          GenServer.cast(worker, {:input_fence, ref})
          Map.put(acc, worker, true)
        end
      end)

    s = %{s | phase: {:fence, pending, ref, from}}
    if is_map_key(pending, pid), do: handle_info({:input_fence, pid, ref}, s), else: {:noreply, s}
  end

  defp item_exit(s, _, _), do: {:noreply, s}

  defp retire(s) do
    pid = s.targets[s.name].pid
    ref = Worker.retire(pid)
    timer = Process.send_after(self(), {:timeout, pid}, s.spec.stop_timeout)
    # Remove routing before accepting any more calls. The old mailbox still
    # drains its accepted work, but cold reads now see the gap generation.
    {:noreply, %{unroute(s) | phase: {:stopping, pid, ref, timer}}}
  end

  defp start_or_stop(s) do
    if is_map_key(s.desired, s.name), do: start(s, 1), else: finish(s)
  end

  defp start(s, attempt) do
    gen = s.generation + 1
    opts = Worker.options(s, s.name, s.desired[s.name], gen)
    {:ok, pid} = Worker.start_link(s, opts)
    timer = Process.send_after(self(), {:timeout, pid}, s.spec.start_timeout)

    {:noreply,
     %{
       s
       | workers: %{pid => s.name},
         phase: {:starting, pid, attempt, gen, timer}
     }}
  end

  defp finish(s) do
    s = %{s | phase: :idle, edits: %{}}
    # An initially off singleton is resolved, not waiting for a worker.
    s = if s.ready or is_map_key(s, :stream), do: s, else: Stream.broadcast(s, Stream.absent(s))

    {:noreply, s}
  end

  defp lookup(s, event, payload) when is_atom(event), do: dispatch(s, s.name, event, payload)

  defp lookup(%{stream: _} = s, {id, ref, event}, payload) when is_atom(event) do
    key = {s.name, id}

    case s.desired[key] do
      %{event_ref: ^ref} -> dispatch(s, key, event, payload)
      _ -> {:noreply, s}
    end
  end

  defp lookup(s, _, _), do: {:noreply, s}

  defp dispatch(s, key, event, payload) do
    if worker = s.targets[key], do: Solve.Controller.dispatch(worker.pid, event, payload)
    {:noreply, s}
  end

  defp publish_loss(s) do
    u = Stream.absent(s)
    Subscriptions.notify(s.name, u, s)
    Stream.broadcast(s, u)
  end

  defp exited(pid, reason, s) do
    case s.phase do
      {:starting, ^pid, attempt, gen, timer} ->
        Process.cancel_timer(timer)
        retry(%{s | generation: gen}, attempt, reason)

      {:opening, ^pid, attempt, timer} ->
        Process.cancel_timer(timer)
        retry(s, attempt, reason)

      {:expired, ^pid, attempt} ->
        retry(s, attempt, :timeout)

      {:sender_exit, _} = failure ->
        stopped(s, failure, false)

      {:fence, _, _, from} ->
        GenServer.reply(from, {:error, reason})
        stopped(s, reason, false)

      {:stopping, ^pid, ref, timer} ->
        Process.cancel_timer(timer)
        stopped(s, reason, reason == {:shutdown, ref})

      _ ->
        stopped(s, reason, false)
    end
  end

  defp retry(s, attempt, reason) do
    # An admitted worker may have died partway through its first fan-out.
    # Never resolve a pending app startup with a synthetic loss.
    admitted = is_map_key(s.targets, s.name)
    s = unroute(s)
    s = if admitted and s.ready, do: publish_loss(s), else: s

    with {:ok, s} <- Restarts.record_failure(s.name, reason, s, attempt),
         do: start(s, attempt + 1)
  end

  defp unroute(%{targets: targets} = s) when map_size(targets) == 0, do: s
  defp unroute(s), do: %{s | targets: %{}, generation: s.generation + 1}

  defp stopped(%{sender: pid} = s, reason, planned) when is_pid(pid) do
    send(pid, {:close, s.token})
    {:noreply, %{unroute(s) | phase: {:draining, reason, planned}}}
  end

  defp stopped(s, reason, planned) do
    s = unroute(s)

    cond do
      planned and is_map_key(s.desired, s.name) ->
        # Cold acquisition must not return a dead PID. Existing observers
        # see just the successor, not a synthetic stop during replacement.
        start(s, 1)

      planned ->
        finish(publish_loss(s))

      true ->
        s = publish_loss(s)
        with {:ok, s} <- Restarts.record_failure(s.name, reason, s), do: start_or_stop(s)
    end
  end
end
