defmodule Solve.Runtime do
  @moduledoc false

  alias Solve.Collection
  alias Solve.CollectionDelivery
  alias Solve.CollectionProjection
  alias Solve.Controller
  alias Solve.ControllerSpec
  alias Solve.DependencyGraph
  alias Solve.DependencyUpdate
  alias Solve.DependencyUsage
  alias Solve.Message
  alias Solve.SubscriberIndex
  alias Solve.Update

  @restart_limit 3
  @restart_window 5_000
  @attachment_attempts 3
  @attachment_timeout 1_000
  @attachment_wait_us @attachment_timeout * 1_000
  @retry_delay 100

  def init(module, opts) do
    Process.flag(:trap_exit, true)
    graph = DependencyGraph.resolve_module!(module)
    {:ok, supervisor} = DynamicSupervisor.start_link(strategy: :one_for_one)

    try do
      timeout = Keyword.get(opts, :controller_start_timeout, 5_000)

      unless is_integer(timeout) and timeout > 0,
        do:
          raise(
            ArgumentError,
            "controller_start_timeout must be a positive number of milliseconds"
          )

      state = build_state(graph, supervisor, Keyword.get(opts, :params, %{}), timeout)

      case reconcile_names(graph.sorted_controller_names, state) do
        {:ok, state} ->
          {:ok, reset_attachment_budget(state)}

        {:stop, reason, state} ->
          terminate(reason, state)
          {:stop, reason}
      end
    catch
      kind, reason ->
        stop_supervisor(supervisor)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  def terminate(_reason, state), do: stop_supervisor(state.supervisor)

  def handle_call({operation, target, subscriber}, {caller, _tag}, state)
      when operation in [:subscribe, :snapshot] and is_pid(subscriber) do
    cond do
      not valid_target?(target, state) ->
        {:reply, nil, state}

      target_pid(target, state) in [caller, subscriber] ->
        {:reply, {:error, :reentrant_subscribe}, state}

      true ->
        state = register_subscriber(target, subscriber, state)
        {snapshot, state} = subscribe_target(target, subscriber, state, 0)
        reply = if operation == :snapshot, do: snapshot, else: snapshot.exposed_state
        {:reply, reply, reset_attachment_budget(state)}
    end
  end

  def handle_call({:unsubscribe, target, subscriber}, {caller, _tag}, state)
      when is_pid(subscriber) do
    pid = target_pid(target, state)

    if pid == caller and subscriber != self() and Process.alive?(pid) do
      {:reply, {:error, :reentrant_unsubscribe}, state}
    else
      state = unregister_subscriber(target, subscriber, state)
      state = if is_pid(pid), do: check_inputs(source_name(target), nil, state), else: state
      result = if subscriber == self(), do: :ok, else: unsubscribe_external(pid, subscriber)
      {:reply, result, reset_attachment_budget(state)}
    end
  end

  def handle_call({:controller_pid, target}, _from, state) do
    {:reply, target_pid(target, state), state}
  end

  def handle_call({:controller_events, target}, _from, state) do
    {:reply, Map.get(state.events, source_name(target)), state}
  end

  def handle_call({:controller_variant, source}, _from, state) do
    spec = Map.get(state.controller_specs_by_name, source)
    {:reply, if(spec, do: spec.variant), state}
  end

  def handle_call(_message, _from, state), do: {:reply, {:error, :unsupported_call}, state}

  def handle_cast({:dispatch, target, event, payload}, state) do
    if pid = target_pid(target, state), do: Controller.dispatch(pid, event, payload)
    {:noreply, state}
  end

  def handle_cast(_message, state), do: {:noreply, state}

  def handle_info(%Message{type: :update, payload: %Update{app: app} = update}, state)
      when app == self() do
    case Map.get(state.targets, update.controller_name) do
      %{pid: pid, snapshot: current} when pid == update.pid ->
        if same_generation?(update.version, current.version) and
             Update.newer?(update.version, current.version) do
          state = put_in(state.targets[update.controller_name].snapshot, update)
          state = refresh_collection_value(update.controller_name, state)
          noreply(reconcile_revision(update.controller_name, state))
        else
          {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  # A changed callback can run before the next lifecycle traversal. Only a
  # current child holding this plan's token can request its one-way expansion.
  def handle_info({:restore_inputs, {name, _} = target, pid, generation, token}, state)
      when is_pid(pid) and is_reference(token) do
    with %{pid: ^pid, snapshot: %{version: {^generation, _}}} <- state.targets[target],
         %{guard: {^token, _}} = plan <- state.input_plans[name] do
      state = restore_inputs(name, plan, nil, state)
      {:noreply, reset_attachment_budget(state)}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_info({:repair_collection, target, pid, generation, key, token}, state)
      when is_pid(pid) and is_reference(token) do
    name = source_name(target)

    # Reply in sender order using the declared projection, never a source or
    # destination supplied by the request without checking the live target.
    with %{pid: ^pid, snapshot: %{version: {^generation, _}}} <- state.targets[target],
         %{^key => _} <- state.collection_inputs[name] do
      binding =
        Enum.find(state.controller_specs_by_name[name].dependency_bindings, &(&1.key == key))

      message = dependency_message(binding, state.sources[binding.source])
      send(pid, %{message | op: {:collection_repair, token}})
    end

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state)
      when is_reference(ref) and is_pid(pid) do
    case Map.get(state.target_by_monitor, ref) do
      nil ->
        if Map.get(state.subscriber_monitors, pid) == ref do
          {:noreply, remove_subscriber(pid, state)}
        else
          {:noreply, state}
        end

      target ->
        noreply(controller_down(target, reason, state))
    end
  end

  def handle_info({:EXIT, supervisor, reason}, %{supervisor: supervisor} = state) do
    {:stop, {:controller_supervisor_exit, reason}, state}
  end

  def handle_info(
        {:dependency_attached, target, subscriber, key, ref, %Update{app: app, pid: pid} = value},
        state
      )
      when app == self() do
    # A timed-out call may complete after the final retry. Only the current
    # dependent and its still-pending source/ref pair can accept confirmation.
    case state.targets[target] do
      %{
        pid: ^subscriber,
        binding_retry: %{sources: %{^key => %{pid: ^pid, ref: ^ref} = entry}} = retry
      } ->
        state = install_single_binding(target, key, entry, value, state)
        # Only this key changed. Don't rescan other pending aliases per reply.
        retry = remove_pending_binding(retry, key)
        {:noreply, put_in(state.targets[target].binding_retry, retry)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:retry_attachment, _, _, _, _, _} = message, state),
    do: enqueue_retry(message, state)

  def handle_info({:retry_bindings, _, _, _, _} = message, state),
    do: enqueue_retry(message, state)

  def handle_info(:drain_attachment_retry, state) do
    case :queue.out(state.retry_queue) do
      {{:value, message}, rest} ->
        state = run_retry(message, %{state | retry_queue: rest})
        unless :queue.is_empty(rest), do: send(self(), :drain_attachment_retry)
        {:noreply, reset_attachment_budget(state)}

      {:empty, _} ->
        {:noreply, state}
    end
  end

  def handle_info(:prune_restart_history, state) do
    state = %{state | restart_history: recent_history(state.restart_history), restart_timer: nil}
    {:noreply, schedule_pruning(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A burst of expired timers must not become a burst of blocking calls ahead
  # of the app mailbox. Service one target per turn, rechecking ownership then.
  defp enqueue_retry(message, state) do
    if :queue.is_empty(state.retry_queue), do: send(self(), :drain_attachment_retry)
    {:noreply, %{state | retry_queue: :queue.in(message, state.retry_queue)}}
  end

  defp run_retry({:retry_attachment, target, subscriber, generation, token, attempt}, state) do
    key = {target, subscriber}

    cond do
      Map.get(state.pending_attachments, key) != {generation, token} ->
        state

      target_generation(target, state) == generation and subscribed?(target, subscriber, state) ->
        {_, state} = subscribe_target(target, subscriber, state, attempt)
        state

      true ->
        %{state | pending_attachments: Map.delete(state.pending_attachments, key)}
    end
  end

  defp run_retry({:retry_bindings, target, generation, token, attempt} = message, state) do
    case Map.get(state.targets, target) do
      %{
        snapshot: %{version: {^generation, _}},
        binding_retry: %{token: ^token, attempt: ^attempt, timer: timer}
      }
      when timer != nil ->
        # Expansion happens at most once and can invalidate this attempt.
        case check_inputs(source_name(target), nil, state) do
          ^state -> sync_bindings(target, state, true)
          restored -> run_retry(message, restored)
        end

      _ ->
        state
    end
  end

  defp build_state(graph, supervisor, params, start_timeout) do
    specs =
      Map.new(graph.controller_specs_by_name, fn {name, spec} ->
        spec =
          if spec.params == (&ControllerSpec.default_params/1),
            do: %{spec | params: true},
            else: spec

        {name, spec}
      end)

    graph = %{graph | controller_specs_by_name: specs}

    events =
      Map.new(graph.controller_specs_by_name, fn {name, spec} ->
        Code.ensure_loaded(spec.module)

        {name,
         if(function_exported?(spec.module, :__events__, 0),
           do: spec.module.__events__(),
           else: []
         )}
      end)

    sources =
      Map.new(graph.controller_specs_by_name, fn {name, spec} ->
        snapshot = %Update{
          app: self(),
          controller_name: name,
          exposed_state: nil,
          version: {0, 0},
          events: events[name]
        }

        snapshot =
          if spec.variant == :collection,
            do: %{snapshot | kind: :collection, exposed_state: Collection.empty(), routes: %{}},
            else: snapshot

        {name, snapshot}
      end)

    {delivery, plans} = DependencyUsage.delivery_specs(specs)

    Map.merge(graph, %{
      delivery_specs: delivery,
      input_plans: plans,
      supervisor: supervisor,
      start_timeout: start_timeout,
      app_params: params,
      generation: 0,
      targets: %{},
      revision_dependents: revision_dependents(graph.dependents_map, specs),
      collection_bindings: collection_bindings(delivery),
      collection_inputs: CollectionDelivery.inputs(delivery),
      collection_edit: nil,
      projection_slots: CollectionProjection.slots(specs),
      projections: %{},
      target_by_monitor: %{},
      sources: sources,
      events: events,
      subscribers: %{},
      subscriber_targets: %{},
      subscriber_monitors: %{},
      pending_attachments: %{},
      attachment_wait_us: @attachment_wait_us,
      retry_queue: :queue.new(),
      restart_history: %{},
      restart_timer: nil
    })
  end

  defp reconcile_names(names, state) do
    Enum.reduce_while(names, {:ok, state}, fn name, {:ok, acc} ->
      case reconcile_source(name, acc) do
        {:ok, _, next} -> {:cont, {:ok, next}}
        {:stop, _, _} = stop -> {:halt, stop}
      end
    end)
  end

  # Singleton values already flow directly. Only dynamic params and collections
  # need the coordinator on a revision. Store just the lists that differ.
  defp revision_dependents(dependents, specs) do
    for {source, names} <- dependents,
        names != [],
        specs[source].variant == :singleton,
        selected = Enum.reject(names, &fixed_singleton?(specs[&1])),
        selected != names,
        into: %{},
        do: {source, selected}
  end

  defp fixed_singleton?(%{variant: :singleton, params: params}), do: not is_function(params)
  defp fixed_singleton?(_spec), do: false

  # The graph deduplicates edges, but each alias must still arrive separately
  # in declaration order. Single-source specs already have the right list.
  defp collection_bindings(specs) do
    for {name, %{dependencies: [_, _ | _]} = spec} <- specs,
        groups = collection_groups(spec.dependency_bindings),
        source <- spec.dependencies,
        specs[source].variant == :collection,
        into: %{},
        do: {{name, source}, Map.get(groups, source, [])}
  end

  defp collection_groups(bindings) do
    bindings
    |> Enum.filter(&(&1.kind == :collection))
    |> Enum.group_by(& &1.source)
  end

  defp reconcile_revision({source, _id}, state),
    do: propagate(Map.fetch!(state.dependents_map, source), state, {:collection_revision, source})

  defp reconcile_revision(source, state) do
    names =
      case state.revision_dependents do
        %{^source => selected} -> selected
        _ -> Map.fetch!(state.dependents_map, source)
      end

    propagate(names, state, :singleton_revision)
  end

  # Identity changes (including recursive replacements) always take every edge.
  defp reconcile_dependents(source, state),
    do: propagate(Map.fetch!(state.dependents_map, source), state, :full)

  defp propagate(names, state, mode) do
    Enum.reduce_while(names, {:ok, state}, fn name, {:ok, acc} ->
      name |> reconcile_changed_source(acc, mode) |> continue_reconciling()
    end)
  end

  defp reconcile_changed_source(name, state, mode) do
    case reconcile_source(name, state, mode) do
      {:ok, true, next} -> reconcile_dependents(name, next)
      {:ok, false, next} -> {:ok, next}
      stop -> stop
    end
  end

  defp continue_reconciling({:ok, _} = result), do: {:cont, result}
  defp continue_reconciling(stop), do: {:halt, stop}

  defp reconcile_source(name, state, mode \\ :full) do
    spec = Map.fetch!(state.controller_specs_by_name, name)
    {params, context, state} = reconciliation_inputs(spec, state)

    inputs = %{
      dependencies: context && context.dependencies,
      mode: binding_mode(mode, spec, state),
      seed: nil
    }

    case spec.variant do
      :singleton ->
        # Only this target can advance the generation in reconcile_target.
        # Its retained PID cannot publish a new snapshot until a later turn.
        case reconcile_target(name, spec, params, spec.callbacks, state, inputs) do
          {:ok, next} -> {:ok, next.generation != state.generation, next}
          stop -> stop
        end

      :collection ->
        with {:ok, entries, desired} <- collected_entries(spec, params, context),
             state = check_inputs(name, inputs.dependencies, state),
             {:ok, next, changes} <-
               reconcile_items(state.delivery_specs[name], entries, desired, state, inputs) do
          finish_collection(name, entries, changes, next)
        else
          {:error, reason} -> {:stop, reason, state}
          stop -> stop
        end
    end
  end

  defp check_inputs(name, dependencies, %{input_plans: plans} = state)
       when is_map_key(plans, name) do
    plan = Map.fetch!(plans, name)

    cond do
      DependencyUsage.changed?(plan, state.controller_specs_by_name[name].module) ->
        restore_inputs(name, plan, dependencies, state)

      is_map(dependencies) ->
        # Remember only references to accepted sources, once per collection.
        # If the next revision discovers a reload, it still needs a previous
        # value for each alias. Do not retain extra filtered projections.
        previous = Map.new(plan.source_names, &{&1, snapshot(&1, state)})
        put_in(state.input_plans[name].previous, previous)

      true ->
        state
    end
  end

  defp check_inputs(_, _, state), do: state

  # Deoptimize this consumer for the remainder of this app instance. Do not
  # run params/collect again or overwrite live keys that may already be ahead
  # of the app. A single shared seed also covers suspended siblings.
  defp restore_inputs(name, plan, dependencies, state) do
    spec = Map.fetch!(state.controller_specs_by_name, name)
    delivery = Map.put(state.delivery_specs, name, spec)

    state = %{
      state
      | delivery_specs: delivery,
        input_plans: Map.delete(state.input_plans, name),
        collection_inputs: CollectionDelivery.inputs(delivery),
        collection_bindings: collection_bindings(delivery)
    }

    {values, versions} = previous_inputs(plan)
    bindings = seed_bindings(versions)
    inputs = Map.get(state.collection_inputs, name, %{})
    keys = for %{kind: :single, key: key} <- plan.omitted, do: key

    # The published ID list is not current if a load interrupts startup.
    for {{^name, _} = target, record} <- state.targets, reduce: state do
      acc ->
        GenServer.cast(
          record.pid,
          {:restore_inputs, self(), target_generation(target, acc), plan.guard, values, versions,
           inputs}
        )

        # Fence queued monitor-only confirmations with fresh live refs. Leave
        # unrelated pending attempts and all installed streams in place.
        acc = Enum.reduce(keys, acc, &detach_monitor(target, &1, &2))
        acc = update_in(acc.targets[target].bindings, &Map.merge(&1, bindings))
        sync_bindings(target, acc, false, dependencies)
    end
  end

  # Installing a missing input is not a user-visible value change. Seed
  # the previous view, then let ordinary sync deliver each real change.
  defp previous_inputs(%{previous: sources}) when map_size(sources) == 0, do: {%{}, %{}}

  defp previous_inputs(%{omitted: omitted, previous: sources}) do
    Enum.reduce(omitted, {%{}, %{}}, fn binding, {values, versions} ->
      source = Map.fetch!(sources, binding.source)

      {Map.put(values, binding.key, binding_value(binding, source)),
       Map.put(versions, binding.key, source.version)}
    end)
  end

  defp detach_monitor(target, key, state) do
    record = state.targets[target]
    retry = record.binding_retry

    case retry && retry.sources[key] do
      %{monitor_only: true} = pending ->
        state = put_in(state.targets[target].binding_retry, remove_pending_binding(retry, key))
        unsubscribe_binding(pending, state)

      _ ->
        unsubscribe_binding(record.bindings[key], state)
    end
  end

  # Select once for the whole consumer, including all its retained children.
  defp binding_mode({:collection_revision, source}, %{dependencies: [source]} = spec, state),
    do: {:snapshots, state.delivery_specs[spec.name].dependency_bindings, state.sources[source]}

  defp binding_mode({:collection_revision, source}, spec, state) do
    case Map.fetch(state.collection_bindings, {spec.name, source}) do
      {:ok, bindings} -> {:snapshots, bindings, state.sources[source]}
      :error -> :full
    end
  end

  defp binding_mode(mode, _spec, _state), do: mode

  defp reconciliation_inputs(%{params: params} = spec, state) do
    if params in [nil, false] or fixed_singleton?(spec) do
      # Literal singletons need all values only at startup. A retained one
      # projects individual snapshots after checking their binding versions.
      {params, nil, state}
    else
      {values, state} = lifecycle_dependencies(spec, state)
      context = %{dependencies: values, app_params: state.app_params}
      params = if is_function(params, 1), do: params.(context), else: params
      {params, context, state}
    end
  end

  defp lifecycle_dependencies(%{name: name} = spec, state) do
    case state.projection_slots do
      %{^name => slots} -> projected_dependencies(spec, slots, state)
      _ -> {dependency_values(spec, state), state}
    end
  end

  defp projected_dependencies(spec, slots, state) do
    {values, cache} =
      Enum.reduce(spec.dependency_bindings, {%{}, state.projections}, fn binding,
                                                                         {values, cache} ->
        key = binding.key
        source = snapshot(binding.source, state)

        {value, cache} =
          case slots do
            %{^key => slot} -> CollectionProjection.fetch(cache, slot, source, binding.filter)
            _ -> {binding_value(binding, source), cache}
          end

        {Map.put(values, key, value), cache}
      end)

    {values, %{state | projections: cache}}
  end

  defp finish_collection(name, entries, changes, state) do
    old = state.sources[name]

    if changes == [] and same_live_order?(entries, old.exposed_state.ids) do
      {:ok, false, state}
    else
      ids = for {id, params, _} <- entries, params not in [nil, false], do: id

      {items, routes} =
        Enum.reduce(changes, {old.exposed_state.items, old.routes}, fn id, acc ->
          materialize_item({name, id}, state, acc)
        end)

      value = %Collection{ids: ids, items: items}
      {:ok, true, publish_collection(old, value, routes, state)}
    end
  end

  defp same_live_order?([{_, params, _} | rest], ids) when params in [nil, false],
    do: same_live_order?(rest, ids)

  defp same_live_order?([{id, _, _} | rest], [id | ids]), do: same_live_order?(rest, ids)
  defp same_live_order?([], []), do: true
  defp same_live_order?(_, _), do: false

  defp reconcile_items(spec, entries, desired, state, inputs) do
    {state, removed} =
      Enum.reduce(state.sources[spec.name].exposed_state.ids, {state, []}, fn id, acc ->
        if is_map_key(desired, id) do
          acc
        else
          {current, removed} = acc
          {stop_target({spec.name, id}, current), [id | removed]}
        end
      end)

    # The coordinator's accepted source versions are fixed for the whole batch.
    seed = if entries != [], do: startup_seed(spec, state, inputs.dependencies)
    inputs = %{inputs | seed: seed}

    Enum.reduce_while(entries, {:ok, state, removed}, fn {id, params, callbacks},
                                                         {:ok, acc, changes} ->
      callbacks = Map.merge(spec.callbacks, callbacks)

      # Starts, replacements and stops advance the generation. A retained
      # child's accepted value can only change in a later mailbox turn.
      case reconcile_target({spec.name, id}, spec, params, callbacks, acc, inputs) do
        {:ok, next} when next.generation == acc.generation -> {:cont, {:ok, next, changes}}
        {:ok, next} -> {:cont, {:ok, next, [id | changes]}}
        stop -> {:halt, stop}
      end
    end)
  end

  defp reconcile_target(target, _spec, params, _callbacks, state, _inputs)
       when params in [nil, false],
       do: {:ok, stop_target(target, state)}

  defp reconcile_target(target, spec, params, callbacks, state, inputs) do
    case Map.get(state.targets, target) do
      %{params: previous} = current when previous == params ->
        state =
          if current.callbacks !== callbacks do
            Controller.update_callbacks(current.pid, callbacks)
            put_in(state.targets[target].callbacks, callbacks)
          else
            state
          end

        case inputs.mode do
          :singleton_revision ->
            {:ok, state}

          :full ->
            {:ok, sync_bindings(target, state, false, inputs.dependencies)}

          {:snapshots, bindings, source} ->
            {:ok, sync_collection_bindings(target, state, bindings, source, inputs.dependencies)}
        end

      _ ->
        seed = inputs.seed || startup_seed(spec, state, inputs.dependencies)
        start_target(target, spec, params, callbacks, state, seed)
    end
  end

  # Don't feed a partial binding list to the retry machinery: it would
  # cancel unrelated attempts. Recursive changes still use a full sync.
  defp sync_collection_bindings(target, state, bindings, source, dependencies) do
    Enum.reduce(bindings, state, &sync_snapshot_binding(target, &1, source, &2, dependencies))
  end

  defp startup_seed(spec, state, dependencies) do
    versions = dependency_versions(spec, state)
    dependencies = dependencies || dependency_values(spec, state)

    # Retain the full context in the coordinator. Project only the shared
    # startup seed, never a separate value map per collection child.
    values =
      if map_size(versions) == map_size(dependencies),
        do: dependencies,
        else: Map.take(dependencies, Map.keys(versions))

    %{
      dependencies: values,
      full_inputs: dependencies,
      input_guard: get_in(state.input_plans, [spec.name, :guard]),
      versions: versions,
      bindings: seed_bindings(versions)
    }
  end

  defp seed_bindings(versions),
    do: Map.new(versions, fn {key, version} -> {key, %{pid: nil, version: version}} end)

  defp start_target(target, spec, params, callbacks, state, seed, attempt \\ 1)

  # A previous child can invalidate the batch's shared seed mid-start.
  defp start_target(
         target,
         spec,
         params,
         callbacks,
         state,
         %{input_guard: {_, _}} = seed,
         attempt
       )
       when not is_map_key(state.input_plans, spec.name) do
    full = state.controller_specs_by_name[spec.name]
    seed = startup_seed(full, state, seed.full_inputs)
    start_target(target, full, params, callbacks, state, seed, attempt)
  end

  defp start_target(target, spec, params, callbacks, state, seed, attempt) do
    generation = state.generation + 1
    state = %{state | generation: generation}

    opts = [
      solve_app: self(),
      controller_name: target,
      generation: generation,
      timeout: state.start_timeout,
      params: params,
      dependencies: seed.dependencies,
      dependency_versions: seed.versions,
      collection_inputs: Map.get(state.collection_inputs, spec.name, %{}),
      callbacks: callbacks
    ]

    opts = if seed.input_guard, do: [{:input_guard, seed.input_guard} | opts], else: opts

    child = %{
      id: target,
      start: {spec.module, :start_link, [opts]},
      restart: :temporary,
      shutdown: 1_000
    }

    case start_child(child, state) do
      {:ok, pid, initial} ->
        old = Map.get(state.targets, target)
        state = retire_target(target, state)
        monitor = Process.monitor(pid)

        record = %{
          pid: pid,
          monitor: monitor,
          snapshot: initial,
          params: params,
          callbacks: callbacks,
          bindings: seed.bindings,
          binding_retry: nil
        }

        state = %{
          state
          | targets: Map.put(state.targets, target, record),
            target_by_monitor: Map.put(state.target_by_monitor, monitor, target)
        }

        state =
          if is_atom(target), do: update_in(state.sources, &Map.delete(&1, target)), else: state

        if old, do: terminate_child(state.supervisor, old.pid)
        state = sync_bindings(target, state, false)
        state = attach_subscribers(target, state)
        {:ok, state}

      {:error, {:solve_inputs_changed, token}} when elem(seed.input_guard, 0) == token ->
        state = restore_inputs(spec.name, state.input_plans[spec.name], seed.full_inputs, state)
        start_target(target, spec, params, callbacks, state, seed, attempt)

      {:error, reason} ->
        with {:ok, state} <- record_failure(target, reason, state, attempt) do
          start_target(target, spec, params, callbacks, state, seed, attempt + 1)
        end
    end
  end

  defp start_child(child, state) do
    case DynamicSupervisor.start_child(state.supervisor, child) do
      {:ok, pid} ->
        case safe_snapshot(pid, self()) do
          {:ok, initial} ->
            {:ok, pid, initial}

          {:error, reason} ->
            terminate_child(state.supervisor, pid)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:invalid_controller_start, other}}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp stop_target(target, state) do
    case Map.get(state.targets, target) do
      nil ->
        state

      current ->
        state = retire_target(target, state)
        state = %{state | generation: state.generation + 1}

        stopped = %{
          current.snapshot
          | exposed_state: nil,
            pid: nil,
            version: {state.generation, 0}
        }

        state = if is_atom(target), do: put_in(state.sources[target], stopped), else: state
        notify(target, stopped, state)
        terminate_child(state.supervisor, current.pid)
        state
    end
  end

  defp retire_target(target, state) do
    case Map.pop(state.targets, target) do
      {nil, _} ->
        state

      {current, targets} ->
        cancel_binding_retry(current.binding_retry)

        state =
          Enum.reduce(current.bindings, state, fn {_, entry}, acc ->
            unsubscribe_binding(entry, acc)
          end)

        Process.demonitor(current.monitor, [:flush])
        pending = Map.reject(state.pending_attachments, fn {{name, _}, _} -> name === target end)

        %{
          state
          | targets: targets,
            target_by_monitor: Map.delete(state.target_by_monitor, current.monitor),
            pending_attachments: pending
        }
    end
  end

  defp controller_down(target, reason, state) do
    source = source_name(target)
    state = stop_target(target, state)
    state = refresh_collection_item(target, state)

    with {:ok, state} <- reconcile_dependents(source, state),
         {:ok, state} <- record_failure(target, reason, state),
         {:ok, _, state} <- reconcile_source(source, state) do
      reconcile_dependents(source, state)
    end
  end

  defp sync_bindings(target, state, retry?, dependencies \\ nil) do
    spec = Map.fetch!(state.delivery_specs, source_name(target))
    retry = state.targets[target].binding_retry

    # Issue every missing subscription before waiting for any reply. A slow
    # source can consume the wait budget, never another key's attempt.
    {state, failed, requests} =
      Enum.reduce(spec.dependency_bindings, {state, %{}, []}, fn binding,
                                                                 {acc, failed, requests} ->
        source = snapshot(binding.source, acc)

        case sync_binding(target, binding, source, acc, retry?, dependencies) do
          {:ok, acc} ->
            {acc, failed, requests}

          {:pending, entry} ->
            {acc, Map.put(failed, binding.key, entry), requests}

          {:sent, acc, entry, request} ->
            {acc, failed, [{binding.key, entry, request} | requests]}
        end
      end)

    {state, failed} =
      Enum.reduce(Enum.reverse(requests), {state, failed}, fn request, acc ->
        finish_single_binding(target, request, acc)
      end)

    finish_binding_retry(target, state, failed, retry, retry?)
  end

  defp sync_binding(
         target,
         %{kind: kind} = binding,
         %{pid: pid} = source,
         state,
         retry?,
         _dependencies
       )
       when kind in [:single, :monitor] and is_pid(pid),
       do: sync_single_binding(target, binding, source, state, retry?)

  defp sync_binding(target, %{kind: :monitor, key: key}, _stopped, state, _, _) do
    {old, state} = pop_in(state.targets[target].bindings[key])
    {:ok, unsubscribe_binding(old, state)}
  end

  defp sync_binding(target, binding, source, state, _retry?, dependencies),
    do: {:ok, sync_snapshot_binding(target, binding, source, state, dependencies)}

  defp sync_single_binding(target, binding, %{pid: pid}, state, retry?) do
    record = Map.fetch!(state.targets, target)
    old = Map.get(record.bindings, binding.key)
    pending = record.binding_retry && Map.get(record.binding_retry.sources, binding.key)

    case {old, pending} do
      {%{pid: ^pid}, _} ->
        {:ok, state}

      {_, %{pid: ^pid}} when not retry? ->
        {:pending, pending}

      _ ->
        state = unsubscribe_binding(old, state)
        # A timed-out request may still be queued. Replay it with the same ref.
        entry =
          if match?(%{pid: ^pid}, pending), do: pending, else: binding_entry(pid, binding.kind)

        op = if binding.kind == :monitor, do: :monitor_dependency, else: :subscribe_dependency
        request = :gen_server.send_request(pid, {op, {record.pid, entry.ref}, binding.key})

        {:sent, state, entry, request}
    end
  end

  defp binding_entry(pid, :single), do: %{pid: pid, ref: make_ref()}
  defp binding_entry(pid, :monitor), do: %{pid: pid, ref: make_ref(), monitor_only: true}

  defp finish_single_binding(
         target,
         {key, %{pid: pid, ref: ref} = entry, request},
         {state, failed}
       ) do
    {result, state} = attachment_call(state, &:gen_server.receive_response(request, &1))

    case result do
      {:reply, {:ok, %Update{pid: ^pid} = value, ^ref}} ->
        {install_single_binding(target, key, entry, value, state), failed}

      other ->
        # receive_response abandons the reply on timeout, not the queued call.
        # A cast from the same sender follows it even if no retries remain.
        if other == :timeout, do: GenServer.cast(pid, {:confirm_dependency, target, ref})

        # Preserve a seed across retries, but never keep a detached live ref.
        state =
          if match?(%{ref: _}, state.targets[target].bindings[key]),
            do: update_in(state.targets[target].bindings, &Map.delete(&1, key)),
            else: state

        {state, Map.put(failed, key, entry)}
    end
  end

  defp install_single_binding(target, key, %{monitor_only: true} = entry, _value, state),
    do: put_in(state.targets[target].bindings[key], entry)

  defp install_single_binding(target, key, entry, %{version: version} = value, state) do
    record = state.targets[target]

    # The live snapshot can be newer than the value installed at init.
    unless match?(%{version: ^version}, record.bindings[key]),
      do: send(record.pid, dependency_message(%{key: key}, value))

    put_in(state.targets[target].bindings[key], entry)
  end

  defp sync_snapshot_binding(target, binding, source, state, dependencies) do
    record = Map.fetch!(state.targets, target)
    old = Map.get(record.bindings, binding.key)

    if old == nil or Map.get(old, :version) != source.version do
      state = unsubscribe_binding(old, state)

      edit =
        if state.collection_edit != nil and node(record.pid) == node() do
          CollectionDelivery.edit(state, source_name(target), binding, source, old)
        end

      send(record.pid, edit || dependency_message(binding, source, dependencies))
      put_in(state.targets[target].bindings[binding.key], %{pid: nil, version: source.version})
    else
      state
    end
  end

  defp remove_pending_binding(%{sources: sources} = retry, _key) when map_size(sources) == 1 do
    cancel_binding_retry(retry)
    nil
  end

  defp remove_pending_binding(retry, key),
    do: %{retry | sources: Map.delete(retry.sources, key)}

  defp finish_binding_retry(_target, state, failed, nil, _retry?) when map_size(failed) == 0,
    do: state

  defp finish_binding_retry(target, state, failed, retry, retry?) do
    next =
      cond do
        map_size(failed) == 0 ->
          cancel_binding_retry(retry)
          nil

        retry == nil or
            Enum.any?(failed, fn {key, entry} -> Map.get(retry.sources, key) != entry end) ->
          cancel_binding_retry(retry)
          schedule_binding_retry(target, state, failed, make_ref(), 1)

        retry? and retry.attempt < @attachment_attempts ->
          schedule_binding_retry(target, state, failed, retry.token, retry.attempt + 1)

        retry? ->
          %{retry | sources: failed, timer: nil}

        true ->
          %{retry | sources: failed}
      end

    if next === retry, do: state, else: put_in(state.targets[target].binding_retry, next)
  end

  defp schedule_binding_retry(target, state, sources, token, attempt) do
    timer =
      Process.send_after(
        self(),
        {:retry_bindings, target, target_generation(target, state), token, attempt},
        @retry_delay
      )

    %{sources: sources, token: token, attempt: attempt, timer: timer}
  end

  defp cancel_binding_retry(%{timer: timer}) when is_reference(timer),
    do: Process.cancel_timer(timer)

  defp cancel_binding_retry(_retry), do: :ok

  defp dependency_message(binding, source, dependencies \\ nil) do
    value =
      if dependencies,
        do: Map.fetch!(dependencies, binding.key),
        else: binding_value(binding, source)

    DependencyUpdate.replace(self(), binding.key, value, source.version)
  end

  defp dependency_values(spec, state) do
    Map.new(spec.dependency_bindings, fn binding ->
      {binding.key, binding_value(binding, snapshot(binding.source, state))}
    end)
  end

  defp dependency_versions(spec, state) do
    for binding <- spec.dependency_bindings,
        binding.kind != :monitor,
        into: %{},
        do: {binding.key, snapshot(binding.source, state).version}
  end

  defp binding_value(%{kind: :collection, filter: filter}, source) when is_function(filter, 2),
    do: CollectionProjection.project(source.exposed_state, filter)

  defp binding_value(_binding, source), do: source.exposed_state

  defp unsubscribe_binding(%{pid: pid, ref: ref}, state) when is_pid(pid) do
    {_, state} =
      attachment_call(state, fn timeout ->
        try do
          GenServer.call(pid, {:unsubscribe, ref}, timeout)
        catch
          :exit, _ -> :ok
        end
      end)

    state
  end

  defp unsubscribe_binding(_entry, state), do: state

  # Charge only time inside optional attachment calls, not child startup,
  # graph traversal or user callbacks. Even with no time left, collect replies
  # already in the mailbox and release outstanding request monitors.
  defp attachment_call(state, fun) do
    timeout = div(state.attachment_wait_us, 1_000)
    {elapsed, result} = :timer.tc(fun, [timeout])
    {result, %{state | attachment_wait_us: max(0, state.attachment_wait_us - elapsed)}}
  end

  defp reset_attachment_budget(%{attachment_wait_us: @attachment_wait_us} = state), do: state
  defp reset_attachment_budget(state), do: %{state | attachment_wait_us: @attachment_wait_us}

  defp materialize_item({_, id} = target, state, {items, routes}) do
    case Map.get(state.targets, target) do
      nil ->
        {Map.delete(items, id), Map.delete(routes, id)}

      record ->
        {Map.put(items, id, record.snapshot.exposed_state), Map.put(routes, id, record.pid)}
    end
  end

  defp publish_collection(old, value, routes, state) do
    {generation, revision} = old.version
    next = %{old | exposed_state: value, routes: routes, version: {generation, revision + 1}}
    state = put_in(state.sources[old.controller_name], next)
    notify(old.controller_name, next, state)
    state
  end

  defp refresh_collection_value({source, id} = target, state) do
    old = state.sources[source]
    value = state.targets[target].snapshot.exposed_state

    previous = Map.fetch!(old.exposed_state.items, id)

    if previous === value do
      state
    else
      next =
        publish_collection(old, Collection.put(old.exposed_state, id, value), old.routes, state)

      %{next | collection_edit: {source, id, previous, old.version, next.sources[source].version}}
    end
  end

  defp refresh_collection_value(_target, state), do: state

  defp refresh_collection_item({source, id}, state) do
    old = state.sources[source]

    publish_collection(
      old,
      Collection.delete(old.exposed_state, id),
      Map.delete(old.routes, id),
      state
    )
  end

  defp refresh_collection_item(_target, state), do: state

  defp snapshot(target, state) do
    case Map.get(state.targets, target) do
      %{snapshot: value} ->
        value

      nil ->
        Map.get_lazy(state.sources, target, fn ->
          %Update{
            app: self(),
            controller_name: target,
            exposed_state: nil,
            version: {state.generation, 0},
            events: Map.get(state.events, source_name(target), [])
          }
        end)
    end
  end

  defp target_pid(target, state) do
    case Map.get(state.targets, target) do
      nil -> nil
      record -> record.pid
    end
  end

  defp target_generation(target, state) do
    case Map.get(state.targets, target) do
      %{snapshot: %{version: {generation, _}}} -> generation
      _ -> nil
    end
  end

  defp valid_target?(target, state) when is_atom(target),
    do: Map.has_key?(state.controller_specs_by_name, target)

  defp valid_target?({source, _id}, state) when is_atom(source) do
    match?(%ControllerSpec{variant: :collection}, Map.get(state.controller_specs_by_name, source))
  end

  defp valid_target?(_target, _state), do: false

  defp source_name({source, _id}), do: source
  defp source_name(source) when is_atom(source), do: source
  defp source_name(_target), do: nil

  defp same_generation?({generation, _}, {generation, _}), do: true
  defp same_generation?(_, _), do: false

  defp subscribe_target(target, subscriber, state, attempt) do
    current = snapshot(target, state)

    if current.pid do
      # An immediate read may beat a direct event's restoration request to
      # the app. Order the seed before the subscription handshake.
      state = check_inputs(source_name(target), nil, state)

      finish_subscription(
        safe_snapshot(current.pid, subscriber),
        current,
        subscriber,
        state,
        attempt
      )
    else
      {current, state}
    end
  end

  defp finish_subscription({:ok, value}, current, subscriber, state, attempt) do
    if attempt > 0, do: send(subscriber, Update.message(value))
    pending = Map.delete(state.pending_attachments, {current.controller_name, subscriber})
    {value, %{state | pending_attachments: pending}}
  end

  defp finish_subscription({:error, _}, current, subscriber, state, attempt) do
    alive? = Process.alive?(current.pid)
    key = {current.controller_name, subscriber}
    state = retry_attachment(key, state, attempt, alive?)
    {if(alive?, do: current, else: %{current | exposed_state: nil, pid: nil}), state}
  end

  defp retry_attachment({target, subscriber} = key, state, attempt, alive?) do
    cond do
      not alive? or attempt >= @attachment_attempts ->
        %{state | pending_attachments: Map.delete(state.pending_attachments, key)}

      attempt == 0 and Map.has_key?(state.pending_attachments, key) ->
        state

      true ->
        {generation, token} =
          Map.get_lazy(state.pending_attachments, key, fn ->
            {target_generation(target, state), make_ref()}
          end)

        Process.send_after(
          self(),
          {:retry_attachment, target, subscriber, generation, token, attempt + 1},
          @retry_delay
        )

        put_in(state.pending_attachments[key], {generation, token})
    end
  end

  defp attach_subscribers(target, state) do
    if subscribers = Map.get(state.subscribers, target) do
      current = snapshot(target, state)

      Enum.reduce(subscribers, state, fn subscriber, acc ->
        {result, acc} = attachment_call(acc, &safe_snapshot(current.pid, subscriber, &1))

        {value, acc} = finish_subscription(result, current, subscriber, acc, 0)
        send(subscriber, Update.message(value))
        acc
      end)
    else
      state
    end
  end

  defp notify(target, value, state) do
    if subscribers = Map.get(state.subscribers, target) do
      message = Update.message(value)
      Enum.each(subscribers, &send(&1, message))
    end
  end

  defp register_subscriber(target, subscriber, state) do
    subscribers =
      Map.update(state.subscribers, target, MapSet.new([subscriber]), &MapSet.put(&1, subscriber))

    {monitors, targets} =
      SubscriberIndex.put(state.subscriber_monitors, state.subscriber_targets, subscriber, target)

    %{
      state
      | subscribers: subscribers,
        subscriber_targets: targets,
        subscriber_monitors: monitors
    }
  end

  defp subscribed?(target, subscriber, state) do
    MapSet.member?(Map.get(state.subscribers, target, MapSet.new()), subscriber)
  end

  defp unregister_subscriber(target, subscriber, state) do
    if subscribed?(target, subscriber, state) do
      {monitors, targets} =
        SubscriberIndex.delete(
          state.subscriber_monitors,
          state.subscriber_targets,
          subscriber,
          target
        )

      state = %{state | subscriber_monitors: monitors, subscriber_targets: targets}
      drop_registration(target, subscriber, state)
    else
      state
    end
  end

  defp remove_subscriber(subscriber, state) do
    {owned, monitors, targets} =
      SubscriberIndex.pop_down(state.subscriber_monitors, state.subscriber_targets, subscriber)

    state = %{state | subscriber_monitors: monitors, subscriber_targets: targets}
    Enum.reduce(owned, state, &drop_registration(&1, subscriber, &2))
  end

  defp drop_registration(target, subscriber, state) do
    remaining = MapSet.delete(state.subscribers[target], subscriber)

    subscribers =
      if MapSet.size(remaining) == 0,
        do: Map.delete(state.subscribers, target),
        else: Map.put(state.subscribers, target, remaining)

    %{
      state
      | subscribers: subscribers,
        pending_attachments: Map.delete(state.pending_attachments, {target, subscriber})
    }
  end

  defp unsubscribe_external(nil, _subscriber), do: :ok

  defp unsubscribe_external(pid, subscriber) do
    case Controller.unsubscribe_external(pid, subscriber) do
      :ok -> :ok
      other -> {:error, {:unsubscribe_failed, {:unexpected_reply, other}}}
    end
  catch
    :exit, reason ->
      if Process.alive?(pid) do
        case reason do
          {:timeout, _} -> {:error, :timeout}
          _ -> {:error, {:unsubscribe_failed, reason}}
        end
      else
        :ok
      end
  end

  defp safe_snapshot(pid, subscriber, timeout \\ @attachment_timeout) do
    case Controller.subscribe_snapshot(pid, subscriber, timeout) do
      %Update{pid: ^pid} = value -> {:ok, value}
      other -> {:error, {:invalid_controller_snapshot, other}}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  defp record_failure(target, reason, state, attempt \\ 1) do
    now = System.monotonic_time(:millisecond)
    previous = Map.get(state.restart_history, target, [])
    timestamps = [now | recent_timestamps(previous, now)]
    state = schedule_pruning(put_in(state.restart_history[target], timestamps))

    # A slow start can span the whole rolling window without ever succeeding.
    if attempt > @restart_limit or length(timestamps) > @restart_limit,
      do: {:stop, {:controller_restart_limit_exceeded, target, reason}, state},
      else: {:ok, state}
  end

  defp recent_timestamps(timestamps, now),
    do: Enum.filter(timestamps, &(now - &1 < @restart_window))

  defp recent_history(history) do
    now = System.monotonic_time(:millisecond)

    Enum.reduce(history, %{}, fn {target, timestamps}, acc ->
      case recent_timestamps(timestamps, now) do
        [] -> acc
        recent -> Map.put(acc, target, recent)
      end
    end)
  end

  defp schedule_pruning(%{restart_timer: nil, restart_history: history} = state)
       when map_size(history) > 0 do
    now = System.monotonic_time(:millisecond)

    expires_at =
      Enum.reduce(history, now + @restart_window, fn {_target, timestamps}, earliest ->
        min(earliest, List.last(timestamps) + @restart_window)
      end)

    delay = max(expires_at - now, 1)
    %{state | restart_timer: Process.send_after(self(), :prune_restart_history, delay)}
  end

  defp schedule_pruning(state), do: state

  defp collected_entries(_spec, params, _context) when params in [nil, false],
    do: {:ok, [], %{}}

  defp collected_entries(spec, _params, context) do
    normalize_entries(spec.name, spec.collect.(context))
  rescue
    error -> {:error, {:collect_failed, spec.name, error}}
  end

  defp normalize_entries(source, entries) when is_list(entries),
    do: normalize_entries(source, entries, [], %{})

  defp normalize_entries(source, value), do: {:error, {:invalid_collect_result, source, value}}

  defp normalize_entries(_source, [], acc, seen), do: {:ok, Enum.reverse(acc), seen}

  defp normalize_entries(source, [entry | rest], acc, seen) do
    with {:ok, {id, _, _} = row} <- normalize_entry(source, entry) do
      if is_map_key(seen, id),
        do: {:error, {:duplicate_collected_id, source, id}},
        else: normalize_entries(source, rest, [row | acc], Map.put(seen, id, true))
    end
  end

  defp normalize_entry(source, {id, opts}) when is_list(opts) do
    if Keyword.keyword?(opts) do
      callbacks = Keyword.get(opts, :callbacks) || %{}

      if is_map(callbacks),
        do: {:ok, {id, Keyword.get(opts, :params, true), callbacks}},
        else: {:error, {:invalid_callbacks, source, callbacks}}
    else
      {:ok, {id, opts, %{}}}
    end
  end

  defp normalize_entry(_source, {id, params}), do: {:ok, {id, params, %{}}}
  defp normalize_entry(source, entry), do: {:error, {:invalid_collect_entry, source, entry}}

  defp terminate_child(supervisor, pid) do
    DynamicSupervisor.terminate_child(supervisor, pid)
  catch
    :exit, _ -> :ok
  end

  defp stop_supervisor(supervisor) do
    Supervisor.stop(supervisor, :shutdown, :infinity)
  catch
    :exit, _ -> :ok
  end

  defp noreply({:ok, state}), do: {:noreply, state |> clear_edit() |> reset_attachment_budget()}
  defp noreply({:stop, reason, state}), do: {:stop, reason, clear_edit(state)}

  defp clear_edit(%{collection_edit: nil} = state), do: state
  defp clear_edit(state), do: %{state | collection_edit: nil}
end
