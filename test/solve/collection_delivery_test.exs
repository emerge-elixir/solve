defmodule Solve.CollectionDeliveryTest do
  use ExUnit.Case, async: true

  alias Solve.{Collection, Controller, DependencyUpdate, Lookup, Message}

  defmodule Row do
    use Solve.Controller, events: [:set]
    @impl true
    def init({value, _identity}, _), do: %{value: value}
    def init(layout, _), do: %{value: layout}
    def set(value), do: %{value: value}
  end

  defmodule History do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{history: []}
    @impl true
    def deps_changed(state, values, _), do: %{history: [values | state.history]}
  end

  defmodule Projection do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{history: []}
    @impl true
    def deps_changed(state, %{positive: view}, _), do: %{history: [view | state.history]}
    @impl true
    def expose(state, _, _) do
      # An excluded row advances the version and runs exposure, but not the hook.
      count = Process.get(:exposures, 0) + 1
      Process.put(:exposures, count)
      Map.put(state, :exposures, count)
    end
  end

  defmodule App do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :layout, module: Row, params: & &1.app_params),
        controller!(
          name: :rows,
          module: Row,
          variant: :collection,
          dependencies: [:layout],
          collect: & &1.dependencies.layout.value
        ),
        controller!(name: :sink, module: History, dependencies: [all: collection(:rows)]),
        controller!(
          name: :filtered,
          module: Projection,
          dependencies: [positive: collection(:rows, fn _, row -> row.value > 0 end)]
        ),
        controller!(
          name: :dynamic,
          module: Projection,
          params: fn ctx -> is_struct(ctx.dependencies.positive, Collection) end,
          dependencies: [positive: collection(:rows, fn _, row -> row.value > 0 end)]
        ),
        controller!(
          name: :views,
          module: History,
          dependencies: [
            first: collection(:rows),
            positive: collection(:rows, fn _, row -> row.value > 0 end),
            second: collection(:rows)
          ]
        ),
        controller!(
          name: :copies,
          module: History,
          variant: :collection,
          dependencies: [all: collection(:rows)],
          collect: fn ctx ->
            if get_in(ctx.dependencies.all.items, [1, :value]) == 3,
              do: [stable: true, fresh: true],
              else: [stable: true]
          end
        )
      ]
    end
  end

  @entries [{1, {0, :a}}, {1.0, {0, :b}}, {nil, {1, :c}}, {false, {2, :d}}]

  defp start_graph do
    app = start_supervised!({App, name: nil, params: @entries})
    {app, Solve.controller_pid(app, :sink)}
  end

  defp change(app, target, value) do
    pid = Solve.controller_pid(app, target)
    Controller.dispatch(pid, :set, value)
    :sys.get_state(pid)
    :sys.get_state(app).sources.rows
  end

  test "each revision agrees with a full-snapshot controller including hook history" do
    {app, sink} = start_graph()
    initial = :sys.get_state(sink)

    reference =
      start_supervised!(
        {History,
         params: true,
         solve_app: app,
         dependencies: initial.dependencies,
         dependency_versions: initial.dependency_versions,
         generation: 1}
      )

    Controller.subscribe(sink)
    Controller.subscribe(reference)
    filtered = Solve.controller_pid(app, :filtered)
    dynamic = Solve.controller_pid(app, :dynamic)
    reordered = Enum.reverse(@entries)
    replaced = List.replace_at(reordered, 0, {false, {2, :new}})
    edits = for i <- 1..16, do: {{:rows, Enum.at([1, 1.0, nil, false], rem(i, 4))}, i}

    changes = [
      {{:rows, 1}, 3},
      {{:rows, 1}, 3.0},
      {{:rows, 1}, 3.0},
      {{:rows, 1.0}, -1},
      {{:rows, nil}, 0},
      {:layout, reordered},
      {:layout, replaced},
      {:layout, []},
      {:layout, @entries} | edits
    ]

    for {target, value} <- changes do
      snapshot = change(app, target, value)

      send(
        reference,
        DependencyUpdate.replace(app, :all, snapshot.exposed_state, snapshot.version)
      )

      actual = :sys.get_state(sink)
      expected = :sys.get_state(reference)
      fields = [:state, :exposed_state, :revision, :dependency_versions, :dependencies]
      assert Map.take(actual, fields) === Map.take(expected, fields)
      assert actual.dependencies.all === snapshot.exposed_state
      assert actual.dependency_versions.all == snapshot.version
      views = :sys.get_state(Solve.controller_pid(app, :views))
      assert views.dependencies.first === snapshot.exposed_state
      assert views.dependencies.second === snapshot.exposed_state

      projection =
        Collection.new(Enum.filter(snapshot.exposed_state, fn {_, row} -> row.value > 0 end))

      assert views.dependencies.positive === projection
      compact = :sys.get_state(filtered)
      full = :sys.get_state(dynamic)
      assert full.dependencies.positive === projection
      assert full.dependency_versions.positive == snapshot.version
      assert Map.take(compact, fields) === Map.take(full, fields)
    end

    assert notifications(sink) === notifications(reference)
    refute notifications(sink) == []
  end

  defp notifications(pid) do
    {:messages, messages} = Process.info(self(), :messages)

    for %Message{payload: %{pid: ^pid, version: {_, revision}, exposed_state: value}} <- messages,
        do: {revision, value}
  end

  defp edit(app, base, id, n) do
    %DependencyUpdate{
      app: app,
      key: :all,
      op: {:collection_edit, {0, base}},
      id: id,
      value: %{value: n},
      version: {0, base + 1}
    }
  end

  test "edits check identity and base before applying and cannot change membership" do
    {app, sink} = start_graph()
    initial = :sys.get_state(sink)
    {0, r} = initial.dependency_versions.all
    valid = edit(app, r, 1.0, 7)

    for invalid <- [
          %{valid | app: self()},
          %{valid | key: :other},
          %{valid | version: nil},
          %{valid | version: {0, r + 2}},
          %{valid | value: nil},
          %{valid | value: %URI{}},
          %{valid | op: {:collection_edit, {1, r}}}
        ] do
      send(sink, invalid)
    end

    assert :sys.get_state(sink) === initial
    send(sink, valid)
    send(sink, %{valid | value: %{value: 99}})
    send(sink, edit(app, r + 1, 1.0, 7))
    current = :sys.get_state(sink)
    assert current.dependency_versions.all == {0, r + 2}
    assert current.dependencies.all.items[1].value === 0
    assert current.dependencies.all.items[1.0].value === 7
    assert current.dependencies.all.ids === initial.dependencies.all.ids
    assert length(current.state.history) == 2
  end

  test "a missed revision repairs from the app even when the stream goes quiet" do
    {app, sink} = start_graph()
    before = :sys.get_state(sink)
    change(app, {:rows, false}, 10)
    # Model a lost delivery by restoring the last coherent controller state.
    :sys.replace_state(sink, fn _ -> before end)
    snapshot = change(app, {:rows, nil}, 11)
    :sys.get_state(sink)
    :sys.get_state(app)
    current = :sys.get_state(sink)
    assert current.dependencies.all === snapshot.exposed_state
    assert current.dependency_versions.all === snapshot.version
    assert current.collection_repairs == %{}
    assert length(current.state.history) == 2
  end

  test "only one repair is pending; a later full snapshot fences its delayed reply" do
    {app, sink} = start_graph()
    before = :sys.get_state(sink)
    {0, r} = before.dependency_versions.all
    :sys.suspend(app)

    try do
      send(sink, edit(app, r, :missing, 8))
      for i <- 1..10, do: send(sink, edit(app, r + i, 1, i))
      pending = :sys.get_state(sink)
      assert pending.dependencies === before.dependencies
      assert pending.state === before.state
      assert pending.dependency_versions === before.dependency_versions
      token = pending.collection_repairs.all
      assert is_reference(token)
      {:messages, messages} = Process.info(app, :messages)
      assert [^token] = for({:repair_collection, :sink, ^sink, _, :all, ref} <- messages, do: ref)

      repair = %DependencyUpdate{
        app: app,
        key: :all,
        op: {:collection_repair, make_ref()},
        version: {0, r + 2},
        value: Collection.empty()
      }

      send(sink, repair)
      assert :sys.get_state(sink) === pending
      send(sink, DependencyUpdate.replace(app, :all, before.dependencies.all, {0, r + 1}))
      send(sink, %{repair | op: {:collection_repair, token}})
      current = :sys.get_state(sink)
      assert current.dependencies === before.dependencies
      assert current.collection_repairs == %{}
      assert current.dependency_versions.all == {0, r + 1}
    after
      :sys.resume(app)
    end
  end

  test "repair requires a live generation and an eligible key; equal repair only clears pending" do
    {app, sink} = start_graph()
    before = :sys.get_state(sink)
    {0, r} = before.dependency_versions.all

    dynamic = Solve.controller_pid(app, :dynamic)
    gen = :sys.get_state(dynamic).generation
    :sys.suspend(sink)
    :sys.suspend(dynamic)

    try do
      for {target, pid, generation, key} <- [
            {:sink, self(), before.generation, :all},
            {:sink, sink, before.generation + 1, :all},
            {:sink, sink, before.generation, :missing},
            {:dynamic, dynamic, gen, :positive}
          ] do
        send(app, {:repair_collection, target, pid, generation, key, make_ref()})
      end

      :sys.get_state(app)
      assert {:messages, []} = Process.info(sink, :messages)
      assert {:messages, []} = Process.info(dynamic, :messages)
      refute_received %DependencyUpdate{}
    after
      :sys.resume(sink)
      :sys.resume(dynamic)
    end

    send(sink, edit(app, r + 2, 1, 7))
    :sys.get_state(sink)
    :sys.get_state(app)
    assert :sys.get_state(sink) === before
  end

  test "retirement discards pending repair while other controllers still process events" do
    {app, _} = start_graph()
    snapshot = change(app, {:rows, 1}, 3)
    {0, r} = snapshot.version
    fresh = Solve.controller_pid(app, {:copies, :fresh})
    row = Solve.controller_pid(app, {:rows, 1})
    :sys.suspend(app)

    try do
      # The removal and recreation will be processed before the old request.
      for n <- [4, 3], do: Controller.dispatch(row, :set, n)
      assert :sys.get_state(row).revision == 3
      send(fresh, edit(app, r + 1, 1, 7))
      assert is_reference(:sys.get_state(fresh).collection_repairs.all)
    after
      :sys.resume(app)
    end

    replacement = Solve.controller_pid(app, {:copies, :fresh})
    assert replacement != fresh
    current = :sys.get_state(replacement)
    assert current.collection_repairs == %{}
    assert current.dependency_versions.all == {0, r + 2}
    assert length(current.state.history) == 1
  end

  test "concurrent row streams retain every published revision for a gated consumer" do
    {app, sink} = start_graph()
    initial = Solve.subscribe_snapshot(app, :rows)
    {0, base} = initial.version
    views = Solve.controller_pid(app, :views)
    :sys.suspend(sink)

    snapshots =
      try do
        for id <- [1, 1.0] do
          pid = Solve.controller_pid(app, {:rows, id})

          Task.async(fn ->
            for n <- 1..16, do: Controller.dispatch(pid, :set, n)
            :sys.get_state(pid)
          end)
        end
        |> Task.await_many()

        state = :sys.get_state(app)
        assert state.collection_edit == nil
        assert :sys.get_state(views).dependencies.first === state.sources.rows.exposed_state
        assert {:message_queue_len, 32} = Process.info(sink, :message_queue_len)

        for offset <- 1..32 do
          assert_receive %Message{
            payload: %{controller_name: :rows, version: version, exposed_state: rows}
          }

          assert version == {0, base + offset}
          %{all: rows}
        end
      after
        :sys.resume(sink)
      end

    current = :sys.get_state(sink)
    assert current.state.history === Enum.reverse(snapshots, [%{all: initial.exposed_state}])
    assert current.collection_repairs == %{}

    for id <- [1, 1.0] do
      assert current.dependencies.all.items[id].value == 16
    end
  end

  test "stable filter membership uses compact updates with full-snapshot hook and exposure order" do
    {app, _} = start_graph()
    fixed = Solve.controller_pid(app, :filtered)
    dynamic = Solve.controller_pid(app, :dynamic)
    {0, r} = :sys.get_state(fixed).dependency_versions.positive
    :sys.suspend(fixed)
    :sys.suspend(dynamic)

    try do
      changes = [{nil, 2}, {1.0, -1}, {1, 3}, {nil, 0}, {1, 3.0}, {1.0, -2}]

      full =
        for {id, value} <- changes do
          snapshot = change(app, {:rows, id}, value)

          view =
            Collection.new(Enum.filter(snapshot.exposed_state, fn {_, row} -> row.value > 0 end))

          DependencyUpdate.replace(app, :positive, view, snapshot.version)
        end

      assert {:messages, ^full} = Process.info(dynamic, :messages)

      assert {:messages, [kept, hidden, enter, leave, decimal, hidden_again]} =
               Process.info(fixed, :messages)

      assert kept === %{edit(app, r, nil, 2) | key: :positive}
      assert hidden === excluded(app, r + 1, 1.0)
      assert enter === Enum.at(full, 2)
      assert enter.value.ids === [1, nil, false]
      assert leave === Enum.at(full, 3)
      assert leave.value.ids === [1, false]
      assert decimal === %{edit(app, r + 4, 1, 3.0) | key: :positive}
      assert hidden_again === excluded(app, r + 5, 1.0)
    after
      :sys.resume(fixed)
      :sys.resume(dynamic)
    end

    actual = :sys.get_state(fixed)
    expected = :sys.get_state(dynamic)
    fields = [:dependencies, :dependency_versions, :state, :exposed_state, :revision]
    assert Map.take(actual, fields) === Map.take(expected, fields)
    assert actual.exposed_state.exposures == 7
    assert length(actual.state.history) == 5
    assert actual.dependency_versions.positive == {0, r + 6}
  end

  defp excluded(app, r, id) do
    %{edit(app, r, id, 0) | key: :positive, op: {:collection_excluded, {0, r}}, value: nil}
  end

  test "a hidden edit after a missed entry repairs only the filtered projection" do
    {app, _} = start_graph()
    fixed = Solve.controller_pid(app, :filtered)
    before = :sys.get_state(fixed)
    change(app, {:rows, 1}, 4)

    :sys.replace_state(fixed, fn _ ->
      Process.put(:exposures, before.exposed_state.exposures)
      before
    end)

    snapshot = change(app, {:rows, 1.0}, -1)
    :sys.get_state(fixed)
    :sys.get_state(app)
    current = :sys.get_state(fixed)
    assert current.collection_repairs == %{}
    assert current.dependency_versions.positive == snapshot.version
    assert current.dependencies.positive.ids === [1, nil, false]
    assert current.dependencies.positive.items[1].value == 4
    refute Map.has_key?(current.dependencies.positive.items, 1.0)
    assert current.exposed_state.exposures == 2
    assert length(current.state.history) == 2
  end

  test "exclusions require a filtered key, an absent row and a valid base" do
    {app, sink} = start_graph()
    views = Solve.controller_pid(app, :views)
    before = :sys.get_state(views)
    {0, r} = before.dependency_versions.positive
    message = excluded(app, r, 1.0)
    :sys.suspend(app)

    try do
      send(views, %{message | key: :first})
      send(views, %{message | value: %{value: 1}})
      send(views, %{message | version: {0, r + 2}})
      send(sink, %{message | key: :all})
      assert :sys.get_state(views) === before
      assert :sys.get_state(sink).collection_repairs == %{}
      send(views, %{message | id: false})
      pending = :sys.get_state(views)
      assert is_reference(pending.collection_repairs.positive)
      assert pending.dependencies === before.dependencies
      assert pending.dependency_versions === before.dependency_versions
    after
      :sys.resume(app)
    end
  end

  test "each retained unfiltered key gets one compact edit; membership changes and reorders stay whole" do
    {app, sink} = start_graph()
    views = Solve.controller_pid(app, :views)
    stable = Solve.controller_pid(app, {:copies, :stable})
    pids = [sink, views, stable]
    {0, r} = :sys.get_state(sink).dependency_versions.all
    Enum.each(pids, &:sys.suspend/1)

    try do
      first = change(app, {:rows, 1}, 3)
      fresh = :sys.get_state(Solve.controller_pid(app, {:copies, :fresh}))
      assert fresh.dependencies.all === first.exposed_state
      assert length(fresh.state.history) == 1
      second = change(app, :layout, Enum.reverse(@entries))
      expected = edit(app, r, 1, 3)
      full = DependencyUpdate.replace(app, :all, second.exposed_state, second.version)

      for pid <- [sink, stable] do
        assert {:messages, [^expected, ^full]} = Process.info(pid, :messages)
      end

      assert {:messages, [left, filtered, right, reorder1, reorder2, reorder3]} =
               Process.info(views, :messages)

      assert left === %{expected | key: :first}
      assert right === %{expected | key: :second}

      assert %DependencyUpdate{
               op: :replace,
               key: :positive,
               value: %Collection{ids: [1, nil, false]}
             } = filtered

      assert reorder1 === %{full | key: :first}
      assert reorder3 === %{full | key: :second}

      assert %DependencyUpdate{
               op: :replace,
               key: :positive,
               value: %Collection{ids: [false, nil, 1]}
             } = reorder2
    after
      Enum.each(pids, &:sys.resume/1)
    end
  end

  test "a sender with an uncertain base sends a full replacement only to that binding" do
    {app, sink} = start_graph()
    :sys.replace_state(app, fn s -> put_in(s.targets.sink.bindings.all.version, {0, 0}) end)
    :sys.suspend(sink)

    try do
      next = change(app, {:rows, 1}, 9)
      expected = DependencyUpdate.replace(app, :all, next.exposed_state, next.version)
      assert {:messages, [^expected]} = Process.info(sink, :messages)
    after
      :sys.resume(sink)
    end
  end

  test "raw and Lookup observers retain all rows, order and refreshed routes" do
    {app, _} = start_graph()
    raw = Solve.subscribe(app, :rows)
    cached = Lookup.collection(app, :rows)
    old = cached.items[false].events_

    for {target, value} <- [
          {{:rows, 1}, 3},
          {:layout, List.replace_at(@entries, 3, {false, {2, :new}})}
        ] do
      expected = change(app, target, value)
      assert_receive %Message{payload: ^expected} = msg
      assert expected.exposed_state.ids === raw.ids
      assert map_size(expected.routes) == 4
      assert %{^app => _} = Lookup.handle_message(msg)
      installed = Lookup.collection(app, :rows)
      assert installed.ids === raw.ids
      assert installed.items[1].value == 3
      assert installed.items[1.0].value == 0
    end

    refute Lookup.collection(app, :rows).items[false].events_ == old
  end
end
