defmodule Solve.Runtime.Stream do
  @moduledoc false

  alias Solve.{Collection, Update}
  alias Solve.Runtime.Subscriptions

  # Only the declaration manager edits membership and audience. Each live
  # worker owns one current row. A cold read builds a collection on demand;
  # there is no aggregate value on the publishing manager.
  def install(%{spec: %{variant: :collection}} = s) do
    table = :ets.new(:collection_stream, [:public, :set, read_concurrency: true])

    # No order has been scheduled yet. Even an empty first list must publish.
    s = Map.put(s, :ids, nil)

    Map.put(s, :stream, %{
      table: table,
      ids: [],
      routes: %{},
      revision: 0,
      changes: :queue.new(),
      openings: %{},
      exits: %{}
    })
  end

  def install(s), do: s

  def publisher(%{stream: stream, routes: routes}), do: {stream.table, routes}

  def absent(s), do: absent(s, s.name, s.generation)

  defp absent(s, key, generation) do
    %Update{
      app: s.app,
      controller_name: key,
      version: {generation, 0},
      exposed_state: nil,
      events: s.events
    }
  end

  def wire([], _, _, _, _), do: :ok

  def wire(routes, token, owner, name, update) do
    deliver(routes, {:wire, token, owner, name, update})
  end

  defp deliver([], _), do: :ok

  defp deliver([pid | rest], packet) do
    send(pid, packet)
    deliver(rest, packet)
  end

  defp deliver(routes, packet), do: Enum.each(routes, &send(&1, packet))

  def broadcast(s, update) do
    wire(s.routes, s.token, self(), s.name, update)
    ready(s)
  end

  def ready(%{ready: true} = s), do: s

  def ready(s) do
    send(s.app, {:ready, s.token, self()})
    %{s | ready: true}
  end

  # Register before reading: overlapping sends are fenced by the individual
  # row versions included in the cold seed. Item and list interest are separate.
  def audience(%{stream: stream} = s, key) do
    case s.subscribers[key] do
      nil -> :ets.delete(stream.table, {:watch, key})
      pids -> :ets.insert(stream.table, {{:watch, key}, Enum.to_list(pids)})
    end
  end

  def snapshot(%{name: name} = s, name) do
    rows = for id <- s.stream.ids, row = snapshot(s, {name, id}), row.pid, do: {id, row}

    value = Collection.new(Enum.map(rows, fn {id, u} -> {id, u.exposed_state} end))
    versions = Map.new(rows, fn {id, u} -> {id, {u.pid, u.version}} end)
    routes = Map.new(rows, fn {id, u} -> {id, u.pid} end)
    actions = Map.new(rows, fn {id, u} -> {id, u.event_route} end)

    %{
      collection_update(s, value)
      | routes: routes,
        item_versions: versions,
        event_route: actions
    }
  end

  def snapshot(%{stream: stream} = s, {_, id} = key) do
    # Only the current target can accept actions, and only the committed
    # publisher has a live row. During replacement these can be different.
    case s.targets[key] do
      %{pid: pid} when :erlang.map_get(id, stream.routes) == pid ->
        :ets.lookup_element(stream.table, pid, 2)

      %{pid: pid} ->
        # A retry keeps its opening generation even if other rows advanced.
        worker = Map.fetch!(s.workers, pid)
        absent(s, worker.key, worker.gen - 1)

      nil ->
        absent(s, key, s.generation)
    end
  end

  # PID and version identify the publisher, never the logical event address.
  def worker_snapshot(worker) do
    route =
      case worker.controller_name do
        {_, id} -> {worker.manager, id, worker.membership_ref}
        _ -> worker.manager
      end

    %Update{
      app: worker.solve_app,
      controller_name: worker.controller_name,
      exposed_state: worker.exposed_state,
      version: {worker.generation, worker.revision},
      pid: self(),
      events: worker.module.__events__(),
      event_route: route
    }
  end

  # Workers send values directly. Value-free markers order row revisions
  # with the opening and closing of that generation on the manager stream.
  def publish(%{row_stream: {table, routes}} = worker) do
    %{controller_name: {source, _}} = u = worker_snapshot(worker)
    publish_row(table, u)

    deliver(routes, {:row, worker.graph_token, source, self(), u.version, u.exposed_state})

    send(worker.manager, {:publication, worker.graph_token, %{u | exposed_state: nil}})
  end

  def publish(%{audience: audience} = worker) do
    if worker.routes != [] or is_pid(audience) or MapSet.size(audience) > 0 do
      u = worker_snapshot(worker)
      wire(worker.routes, worker.graph_token, worker.manager, worker.controller_name, u)

      if is_pid(audience), do: send(audience, {worker.graph_token, u}), else: push(audience, u)
    end
  end

  def push(audience, u) do
    if MapSet.size(audience) > 0, do: deliver(MapSet.to_list(audience), Update.message(u))
  end

  # The worker may finish several callbacks, even retire, before membership
  # can be announced. Its graph packets still go directly to the receivers.
  # Only public output racing the opening needs a temporary revision slot.
  defp publish_row(table, %{pid: pid, version: {_, rev}} = u) do
    cond do
      :ets.update_element(table, pid, {2, u}) ->
        notify_row(table, u)

      :ets.insert_new(table, {{pid, rev}, u}) ->
        :ok

      true ->
        # The owner opened the live row between our two ETS operations.
        :ets.update_element(table, pid, {2, u})
        notify_row(table, u)
    end
  end

  # Claim the next unpublished revision and switch to live sends atomically.
  # The sole writer cannot pass a slot it has not yet written.
  defp release(table, %{pid: pid, version: {_, rev}} = last) do
    key = {pid, rev + 1}

    unless :ets.insert_new(table, [{pid, last, key}, {key, :live}]) do
      [{_, u}] = :ets.take(table, key)
      notify_row(table, u)
      release(table, u)
    end
  end

  defp notify_row(table, %{controller_name: {source, id} = key} = u) do
    notify(table, key, u)

    notify(table, source, %{
      u
      | controller_name: source,
        kind: :collection,
        exposed_state: {:item, id, u.exposed_state}
    })
  end

  defp notify(table, key, u) do
    case :ets.lookup(table, {:watch, key}) do
      [] ->
        :ok

      [{_, peers}] ->
        message = Update.message(u)
        for pid <- peers, do: send(pid, message)
    end
  end

  def materialize(
        s,
        source,
        %Update{kind: :collection, exposed_state: {:row, id, pid, version}} = u
      ) do
    {value, rows} = Map.pop!(s.rows, {pid, version})
    current = s.inputs[source]
    ^pid = Map.fetch!(current.routes, id)
    collection = Collection.put(current.exposed_state, id, value)
    s = %{s | rows: rows}
    s = put_in(s.edits[source], {:same, %{id => value}})
    put_in(s.inputs[source], %{u | routes: current.routes, exposed_state: collection})
  end

  def materialize(
        s,
        source,
        %Update{kind: :collection, exposed_state: {:membership, ids, puts}} = u
      ) do
    current = s.inputs[source] || %{exposed_state: Collection.empty(), routes: %{}}

    routes =
      Map.new(ids, fn id ->
        case Map.fetch(puts, id) do
          {:ok, row} -> {id, row.pid}
          :error -> {id, Map.fetch!(current.routes, id)}
        end
      end)

    s = discard_retired(s, current.routes, routes)
    added = Map.new(puts, fn {id, row} -> {id, row.exposed_state} end)
    value = Collection.patch(current.exposed_state, ids, added)
    s = put_in(s.edits[source], {ids, added})
    put_in(s.inputs[source], %{u | exposed_state: value, routes: routes})
  end

  def materialize(s, source, u), do: put_in(s.inputs[source], u)

  # A worker killed during fan-out can leave a value without its ordering
  # marker. Once membership retires the PID no future marker can use it.
  defp discard_retired(%{rows: rows} = s, _, _) when map_size(rows) == 0, do: s

  defp discard_retired(s, previous, current) do
    retired = for {id, pid} <- previous, current[id] != pid, into: %{}, do: {pid, true}

    if map_size(retired) == 0 do
      s
    else
      update_in(s.rows, &Map.reject(&1, fn {{pid, _}, _} -> is_map_key(retired, pid) end))
    end
  end

  # Reserve only structural publications. Decisions, inputs, dispatch and
  # retirement are already sent; none of them is replayed on resolution.
  def schedule(s, ids, stops, starts) do
    st = s.stream

    edit = %{
      ids: ids,
      stops: stops,
      starts: starts,
      added: length(starts),
      removed: length(stops)
    }

    changes = :queue.in(edit, st.changes)
    resolve(put_in(s.stream.changes, changes))
  end

  def open(s, gen, u), do: resolve(put_in(s.stream.openings[gen], {u, []}))
  def close(s, gen, result), do: resolve(put_in(s.stream.exits[gen], result))

  defp resolve(s) do
    case :queue.out(s.stream.changes) do
      {:empty, _} ->
        s

      {{:value, edit}, rest} ->
        if ready?(s.stream, edit) do
          s |> put_in([:stream, :changes], rest) |> commit(edit) |> resolve()
        else
          s
        end
    end
  end

  defp ready?(st, edit) do
    # Avoid walking a large opening repeatedly as each first exposure arrives.
    map_size(st.openings) >= edit.added and map_size(st.exits) >= edit.removed and
      Enum.all?(edit.starts, fn {_, gen} -> is_map_key(st.openings, gen) end) and
      Enum.all?(edit.stops, fn {_, gen, _} -> is_map_key(st.exits, gen) end)
  end

  defp commit(s, edit) do
    added =
      for {{_, id}, gen} <- edit.starts, into: %{}, do: {id, elem(s.stream.openings[gen], 0)}

    {s, failed} = Enum.reduce(edit.stops, {s, []}, &remove(&1, &2, added))
    s = loss(s, failed)
    s = Enum.reduce(added, s, &install/2)
    s = membership(s, edit.ids, added)

    Enum.reduce(edit.starts, s, fn {_, gen}, s ->
      {{row, markers}, openings} = Map.pop!(s.stream.openings, gen)
      release(s.stream.table, row)
      Enum.reduce(Enum.reverse(markers), put_in(s.stream.openings, openings), &marker/2)
    end)
  end

  defp remove({{_, id} = key, gen, version}, {s, failed}, added) do
    {status, exits} = Map.pop!(s.stream.exits, gen)
    {pid, routes} = Map.pop!(s.stream.routes, id)
    [{_, _, slot}] = :ets.take(s.stream.table, pid)
    :ets.delete(s.stream.table, slot)

    if status == :failed or not is_map_key(added, id) do
      Subscriptions.notify(key, absent(s, key, version), s)
    end

    failed = if status == :failed and is_map_key(added, id), do: [id | failed], else: failed
    {%{s | stream: %{s.stream | exits: exits, routes: routes}}, failed}
  end

  defp loss(s, []), do: s

  defp loss(s, failed) do
    ids = Enum.reject(s.stream.ids, &Enum.any?(failed, fn id -> id === &1 end))
    membership(s, ids, %{})
  end

  defp install({id, %{controller_name: key, pid: pid} = u}, s) do
    Subscriptions.notify(key, u, s)
    put_in(s.stream.routes[id], pid)
  end

  defp membership(s, ids, added) do
    {s, u} = revision(put_in(s.stream.ids, ids), {:membership, ids, added})
    Subscriptions.notify(s.name, u, s)
    broadcast(s, u)
  end

  # An opening can still be waiting on a different worker. Keep just the
  # validated markers of this generation until its membership is announced.
  def item(s, id, %{pid: pid, version: {gen, _} = version}) do
    op = {:row, id, pid, version}

    case s.stream.openings do
      %{^gen => {row, markers}} -> put_in(s.stream.openings[gen], {row, [op | markers]})
      _ -> marker(op, s)
    end
  end

  defp marker(op, s) do
    {s, u} = revision(s, op)
    broadcast(s, u)
  end

  defp revision(s, op) do
    s = put_in(s.stream.revision, s.stream.revision + 1)
    {s, collection_update(s, op)}
  end

  defp collection_update(s, value) do
    %Update{
      app: s.app,
      controller_name: s.name,
      events: s.events,
      kind: :collection,
      version: {0, s.stream.revision},
      exposed_state: value
    }
  end
end
