defmodule Solve.OptimizationTest do
  use ExUnit.Case, async: false

  alias Solve.{Collection, Controller, ControllerSpec, DependencyGraph, DependencyUpdate, Lookup}

  defmodule Item do
    use Solve.Controller, events: [:set]
    @impl true
    def init(_params, _dependencies), do: %{value: 0}
    def set(value, state), do: %{state | value: value}

    def handle_info({:inputs, owner}, state, deps) do
      send(owner, {:inputs, self(), deps})
      state
    end
  end

  defmodule Sum do
    use Solve.Controller
    @impl true
    def init(_params, _dependencies), do: %{}
    @impl true
    def expose(_state, %{items: items}, _params),
      do: %{sum: Enum.reduce(items, 0, fn {_, item}, sum -> sum + item.value end)}
  end

  defmodule Graph do
    use Solve
    @impl true
    def controllers do
      [
        controller!(
          name: :items,
          module: Item,
          variant: :collection,
          collect: fn _ -> Enum.map(1..10, &{&1, true}) end
        ),
        controller!(name: :tick, module: Item),
        controller!(
          name: :sum,
          module: Sum,
          dependencies: [
            :tick,
            :inactive,
            items: collection(:items, &__MODULE__.keep/2),
            positive: collection(:items, &__MODULE__.positive/2)
          ]
        ),
        controller!(
          name: :inactive,
          module: Sum,
          params: false,
          dependencies: [items: collection(:items, &__MODULE__.inactive_filter/2)]
        )
      ]
    end

    def keep(_id, _value), do: true
    def positive(_id, %{value: value}), do: value > 0
    def inactive_filter(_id, _value), do: true
  end

  defmodule Fanout do
    use Solve
    @impl true
    def controllers do
      fixed =
        for i <- 1..32 do
          controller!(
            name: :"fixed_#{i}",
            module: Item,
            dependencies: [left: :root, right: :root]
          )
        end

      [
        controller!(name: :root, module: Item),
        controller!(name: :off, module: Item, params: false, dependencies: [:root]),
        controller!(
          name: :constant,
          module: Item,
          params: fn _ -> true end,
          dependencies: [:root]
        ),
        controller!(
          name: :rows,
          module: Item,
          variant: :collection,
          collect: fn _ -> [] end,
          dependencies: [:root]
        )
        | fixed
      ]
    end
  end

  defmodule MixedBindings do
    use Solve
    @impl true
    def controllers do
      aliases = for i <- 1..32, do: {:"alias_#{i}", :tick}
      unrelated = [other: collection(:other)] ++ aliases

      [
        controller!(name: :tick, module: Item),
        controller!(
          name: :rows,
          module: Item,
          variant: :collection,
          collect: fn _ -> [one: true] end
        ),
        controller!(
          name: :other,
          module: Item,
          variant: :collection,
          collect: fn _ -> [two: true] end
        ),
        controller!(
          name: :sink,
          module: Item,
          dependencies:
            [left: collection(:rows)] ++ unrelated ++ [right: collection(:rows, &Graph.keep/2)]
        ),
        controller!(
          name: :copies,
          module: Item,
          variant: :collection,
          dependencies: [view: collection(:rows)] ++ unrelated,
          collect: fn %{dependencies: %{view: view, other: other, alias_32: tick}} ->
            size = if view.items.one.value == 2, do: 17, else: 16
            for i <- 1..size, do: {i, {other.items.two.value, tick.value}}
          end
        )
      ]
    end
  end

  defmodule Projected do
    use Solve
    @impl true
    def controllers do
      visible = &__MODULE__.visible/2

      [
        controller!(name: :catalog, module: Item),
        controller!(name: :tick, module: Item),
        controller!(
          name: :rows,
          module: Item,
          variant: :collection,
          dependencies: [:catalog],
          collect: fn
            %{dependencies: %{catalog: %{value: 0}}} ->
              [{1, true}, {1.0, true}, {nil, true}, {false, true}]

            ctx ->
              ctx.dependencies.catalog.value
          end
        ),
        controller!(
          name: :other,
          module: Item,
          variant: :collection,
          collect: fn _ -> [a: true, b: true, c: true, d: true] end
        ),
        controller!(
          name: :first,
          module: Item,
          params: &__MODULE__.params/1,
          dependencies: [
            :tick,
            view: collection(:rows, visible),
            copy: collection(:rows, visible),
            other: collection(:other, visible),
            integer: collection(:rows, exact(1)),
            float: collection(:rows, exact(1.0))
          ]
        ),
        controller!(
          name: :second,
          module: Item,
          params: &__MODULE__.params/1,
          dependencies: [
            :tick,
            view: collection(:rows, visible),
            integer: collection(:rows, exact(1))
          ]
        ),
        controller!(
          name: :copies,
          module: Item,
          variant: :collection,
          dependencies: [:tick, view: collection(:rows, visible)],
          collect: &__MODULE__.copies/1
        ),
        controller!(
          name: :once,
          module: Item,
          params: fn _ -> true end,
          dependencies: [only: collection(:rows, fn _, _ -> true end)]
        )
      ]
    end

    def visible(_, row), do: row.value >= 0
    defp exact(wanted), do: fn id, _ -> __MODULE__.same?(wanted, id) end
    def same?(wanted, id), do: wanted === id

    def params(%{dependencies: deps, app_params: owner}) do
      send(owner, {:params, deps})
      deps.tick.value != 2
    end

    def copies(%{dependencies: deps, app_params: owner}) do
      send(owner, {:collect, deps})
      [a: true, b: true]
    end
  end

  defmodule Recollect do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :catalog, module: Item),
        controller!(
          name: :rows,
          module: Item,
          variant: :collection,
          dependencies: [:catalog],
          collect: fn
            %{dependencies: %{catalog: %{value: 0}}, app_params: entries} -> entries
            %{dependencies: %{catalog: %{value: {_, entries}}}} -> entries
          end
        )
      ]
    end
  end

  defmodule RaceSource do
    use Solve.Controller, events: [:set]
    @impl true
    def init(_, _), do: %{pid: self(), value: 0}
    def set(value, state), do: %{state | value: value}
  end

  defmodule RaceSink do
    use Solve.Controller
    @impl true
    def init(_, %{left: %{pid: pid, value: 0}, right: %{value: 0}}) do
      # The coordinator is waiting for this child, so only the upcoming live
      # handshakes can observe this revision before the subscriptions exist.
      Controller.dispatch(pid, :set, 1)
      :sys.get_state(pid)
      %{}
    end
  end

  defmodule StartupRace do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :source, module: RaceSource),
        controller!(name: :sink, module: RaceSink, dependencies: [left: :source, right: :source])
      ]
    end
  end

  defmodule Refuses do
    use Solve.Controller
    @impl true
    def init(_params, _dependencies), do: %{attempts: 0, accept?: false}
    defoverridable handle_call: 3
    @impl true
    def handle_call({:subscribe_dependency, _, _} = message, from, state) do
      state = update_in(state.state.attempts, &(&1 + 1))
      if state.state.accept?, do: super(message, from, state), else: {:reply, :failed, state}
    end

    def handle_call(message, from, state), do: super(message, from, state)
  end

  defmodule RetryGraph do
    use Solve
    @impl true
    def controllers do
      Enum.map([:a, :b, :c], &controller!(name: &1, module: Refuses)) ++
        [controller!(name: :sink, module: Item, dependencies: [:a, :b, :c])]
    end
  end

  defmodule PendingWithRows do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :source, module: Refuses),
        controller!(
          name: :rows,
          module: Item,
          variant: :collection,
          collect: fn _ -> [one: true] end
        ),
        controller!(name: :sink, module: Item, dependencies: [:source, view: collection(:rows)])
      ]
    end
  end

  defmodule HookMacro do
    defmacro __using__(_opts) do
      quote do
        @impl true
        def deps_changed(state, _dependencies, _params), do: %{state | value: state.value + 1}
      end
    end
  end

  defmodule MacroHook do
    use Solve.Controller
    use HookMacro
    @impl true
    def init(_params, _dependencies), do: %{value: 0}
  end

  defmodule LateHookMacro do
    defmacro __before_compile__(_env) do
      quote do
        defoverridable deps_changed: 3
        @impl true
        def deps_changed(state, _dependencies, _params), do: %{state | value: state.value + 1}
      end
    end
  end

  defmodule LateHook do
    use Solve.Controller
    @before_compile LateHookMacro
    @impl true
    def init(_params, _dependencies), do: %{value: 0}
  end

  defmodule SuperHook do
    use Solve.Controller
    @impl true
    def init(_params, _dependencies), do: %{value: 0}
    @impl true
    def deps_changed(state, %{special: true}, _params), do: %{state | value: 42}
    def deps_changed(state, dependencies, params), do: super(state, dependencies, params)
  end

  test "absent hooks do no callback/context work, while macro and super overrides remain enabled" do
    patterns = [{Item, :deps_changed, 3}, {Controller, :run_deps_changed, 5}]

    assert {_, [0, 0]} =
             counts(patterns, fn ->
               pid = start_supervised!({Item, params: true})
               for value <- 1..3, do: send(pid, DependencyUpdate.replace(nil, :source, value))
               assert :sys.get_state(pid).dependencies.source == 3
             end)

    macro = start_supervised!({MacroHook, params: true})
    assert Controller.subscribe(macro).value == 1
    send(macro, DependencyUpdate.replace(nil, :source, 1))
    assert Controller.subscribe(macro).value == 2
    super = start_supervised!({SuperHook, params: true})
    assert Controller.subscribe(super).value == 0
    send(super, DependencyUpdate.replace(nil, :special, true))
    assert Controller.subscribe(super).value == 42

    late = start_supervised!({LateHook, params: true})
    assert Controller.subscribe(late).value == 1
    send(late, DependencyUpdate.replace(nil, :source, 1))
    assert Controller.subscribe(late).value == 2
  end

  test "event dispatch does not scan the public event list" do
    pid = start_supervised!({Item, params: true, solve_app: :app})
    assert Item.__events__() == [:set]
    assert Item.__solve_event_arity__(:set) == 2
    assert_raise KeyError, fn -> Item.__solve_event_arity__(:unknown) end

    assert {_, [0, 2]} =
             counts([{Item, :__events__, 0}, {Item, :set, 2}], fn ->
               Controller.dispatch(pid, :set, 1)
               send(pid, {:solve_event, :set, :fixed, :runtime})
               assert :sys.get_state(pid).state.value == {:fixed, :runtime}
             end)
  end

  test "graph compilation builds reverse edges once and keeps aliased dependents in rank order" do
    specs = [
      ControllerSpec.controller!(name: :root, module: Item),
      ControllerSpec.controller!(name: :middle, module: Item, dependencies: [a: :root, b: :root]),
      ControllerSpec.controller!(name: :leaf, module: Item, dependencies: [:root, :middle])
    ]

    assert {{:ok, graph}, [1]} =
             counts([{DependencyGraph, :build_dependents_map, 1}], fn ->
               DependencyGraph.compile(specs)
             end)

    assert graph.sorted_controller_names == [:root, :middle, :leaf]
    assert graph.dependents_map == %{root: [:middle, :leaf], middle: [:leaf], leaf: []}
  end

  test "cycle diagnostics do not walk the already sorted chain" do
    # Put the cycle last in the map's traversal order, not declaration order.
    names = Map.keys(Map.new(1..514, &{String.to_atom("graph_node_#{&1}"), true}))
    {chain, [left, right]} = Enum.split(names, 512)

    {acyclic, tail} =
      Enum.map_reduce(chain, [], fn name, dependencies ->
        {ControllerSpec.controller!(name: name, module: Item, dependencies: dependencies), [name]}
      end)

    specs = [
      ControllerSpec.controller!(name: left, module: Item, dependencies: tail ++ [right]),
      ControllerSpec.controller!(name: right, module: Item, dependencies: [left])
      | acyclic
    ]

    assert {{:error, {:cycle, cycle}}, [3]} =
             counts([{DependencyGraph, :do_find_cycle, 4}], fn ->
               DependencyGraph.compile(specs)
             end)

    assert cycle in [[left, right, left], [right, left, right]]
  end

  test "warm reads and an empty notification drain perform no recovery writes or scans" do
    app = start_supervised!({Graph, name: nil})
    assert Lookup.solve(app, :sum).sum == 0
    Lookup.collection(app, :items)
    assert Lookup.solve(app, :inactive) == nil

    patterns = [
      {Lookup.Recovery, :config_for, 1},
      {Lookup.Recovery, :visible?, 2},
      {Lookup.Recovery, :remember, 5},
      {Lookup.Recovery, :store, 1}
    ]

    assert {_, [0, 0, 0, 0]} =
             counts(patterns, fn ->
               for _ <- 1..100 do
                 assert Lookup.solve(app, :sum).sum == 0
                 assert Enum.count(Lookup.collection(app, :items)) == 10
                 assert Lookup.solve(app, :inactive) == nil
                 assert Lookup.Recovery.take_notifications() == []
               end
             end)
  end

  test "Lookup reuses event maps on edits and reorders but replaces changed routes" do
    entries = [{1, true}, {1.0, true}, {2, true}]
    app = start_supervised!({Recollect, name: nil, params: entries})
    catalog = Solve.controller_pid(app, :catalog)
    original = Lookup.collection(app, :rows)
    row = Solve.controller_pid(app, {:rows, 1})
    Controller.dispatch(row, :set, 7)
    edited = accept_rows(app, 0)
    assert edited.items[1].value == 7
    assert edited.items[1].events_ == original.items[1].events_

    Controller.dispatch(catalog, :set, {1, Enum.reverse(entries)})
    reordered = accept_rows(app, 0)
    assert reordered.ids === [2, 1.0, 1]
    assert reordered.items === edited.items

    Controller.dispatch(catalog, :set, {2, [{2, true}, {1.0, :replacement}, {1, true}]})
    replaced = accept_rows(app, 1)
    refute replaced.items[1.0].events_ == original.items[1.0].events_
    assert replaced.items[1] === edited.items[1]
  end

  test "Lookup checks event lists and validates every row before replacing the cache" do
    app = start_supervised!({Recollect, name: nil, params: [{1, true}, {2, true}]})
    Lookup.collection(app, :rows)
    initial = Solve.subscribe_snapshot(app, :rows, self())
    {generation, revision} = initial.version
    changed = %{initial | events: [:set, :reset], version: {generation, revision + 1}}
    assert %{^app => _} = Lookup.handle_message(Solve.Update.message(changed))
    current = Lookup.collection(app, :rows)
    assert current.items[1].events_.reset == {initial.routes[1], {:solve_event, :reset}}
    assert Lookup.handle_message(Solve.Update.message(initial)) == %{}

    invalid = put_in(changed.exposed_state.items[2], %{events_: %{}})
    next = %{invalid | version: {generation, revision + 2}}

    assert_raise ArgumentError, ~r/reserves :events_/, fn ->
      Lookup.handle_message(Solve.Update.message(next))
    end

    assert Lookup.collection(app, :rows) === current

    missing = %{changed | version: next.version, routes: Map.delete(changed.routes, 1)}
    assert %{^app => _} = Lookup.handle_message(Solve.Update.message(missing))
    assert Lookup.collection(app, :rows).items[1].events_ == %{}
    empty = %{changed | version: {generation, revision + 3}, events: []}
    assert %{^app => _} = Lookup.handle_message(Solve.Update.message(empty))
    assert Lookup.collection(app, :rows).items[2].events_ == %{}
  end

  test "accepted item updates do not enumerate or rewrite address bindings" do
    name = __MODULE__.Aliases
    app = start_supervised!({Recollect, name: name, params: [{1, true}, {1.0, true}]})

    for address <- [app, name, {name, node()}], id <- [1, 1.0] do
      assert Lookup.solve(address, {:rows, id}).value == 0
    end

    assert :ok = Lookup.unsubscribe(name, {:rows, 1})
    refute Lookup.Recovery.visible?(app, {:rows, 1})
    assert Lookup.Recovery.visible?(app, {:rows, 1.0})
    Controller.dispatch(Solve.controller_pid(app, {:rows, 1.0}), :set, 7)
    assert_receive %Solve.Message{payload: %{controller_name: {:rows, 1.0}}} = msg, 1_000

    patterns = [{Lookup.Recovery, :bindings, 0}, {Lookup.Recovery, :store, 1}]

    assert {%{^app => %{refs: [{:rows, 1.0}]}}, [0, 0]} =
             counts(patterns, fn -> Lookup.handle_message(msg) end)

    assert Lookup.solve(name, {:rows, 1.0}).value == 7
    assert :ok = Lookup.unsubscribe(app, {:rows, 1.0})
    refute Lookup.Recovery.visible?(app, {:rows, 1.0})
  end

  test "a new address for an existing ref records intent once, not on every read" do
    app = start_supervised!({Graph, name: __MODULE__.Named})
    Lookup.solve(__MODULE__.Named, :sum)
    assert Lookup.status(app) == :unknown

    assert {_, [1]} =
             counts([{Lookup.Recovery, :remember, 5}], fn ->
               Lookup.solve(app, :sum)
               Lookup.solve(app, :sum)
             end)

    assert Lookup.status(app) == {:connected, app}
  end

  test "literal filters check only the edited row; inactive targets never filter" do
    patterns = [{Graph, :keep, 2}, {Graph, :inactive_filter, 2}]
    assert {app, [10, 0]} = counts(patterns, fn -> start_supervised!({Graph, name: nil}) end)
    child = Solve.controller_pid(app, {:items, 1})

    assert {_, [2, 0]} =
             counts(patterns, fn ->
               Controller.dispatch(child, :set, 7)
               :sys.get_state(child)
               :sys.get_state(app)
               assert Solve.subscribe(app, :sum).sum == 7
             end)
  end

  @tag :capture_log
  test "initial and restarted sinks receive no duplicate seed messages" do
    patterns = [
      {Solve.Runtime, :dependency_message, 3},
      {Controller, :__handle_dependency_update_message__, 2}
    ]

    assert {{app, original}, [0, 0]} =
             counts(patterns, fn ->
               app = start_supervised!({Graph, name: nil})
               sink = Solve.controller_pid(app, :sum)
               assert :sys.get_state(sink).dependencies.inactive == nil
               {app, sink}
             end)

    assert {replacement, [0, 0]} =
             counts(patterns, fn ->
               Process.exit(original, :kill)
               await(fn -> Solve.controller_pid(app, :sum) not in [nil, original] end)
               sink = Solve.controller_pid(app, :sum)
               assert :sys.get_state(sink).dependencies.items.ids == Enum.to_list(1..10)
               sink
             end)

    state = :sys.get_state(app)
    versions = :sys.get_state(replacement).dependency_versions
    bindings = state.targets.sum.bindings
    assert bindings.items.version == versions.items
    assert bindings.positive.version == versions.positive
    assert bindings.inactive.version == versions.inactive
    assert bindings.tick.pid == state.targets.tick.pid
    assert is_reference(bindings.tick.ref)
  end

  test "collection children share a version seed but install independent live refs" do
    entries = for id <- 1..10, do: {id, true}
    patterns = [{Solve.Runtime, :dependency_versions, 2}, {Solve.Runtime, :dependency_message, 3}]

    assert {app, [builds, 0]} =
             counts(patterns, fn -> start_supervised!({Recollect, name: nil, params: entries}) end)

    assert builds <= 2
    state = :sys.get_state(app)
    refs = for {id, _} <- entries, do: state.targets[{:rows, id}].bindings.catalog.ref
    assert MapSet.size(MapSet.new(refs)) == 10

    for {id, _} <- entries do
      row = state.targets[{:rows, id}].pid

      assert :sys.get_state(row).dependency_versions.catalog ==
               state.targets.catalog.snapshot.version

      send(row, {:inputs, self()})
      assert_receive {:inputs, ^row, %{catalog: %{value: 0}}}
    end
  end

  test "a newer live handshake reaches each alias during startup and later updates stay direct" do
    assert {app, [2]} =
             counts([{Solve.Runtime, :dependency_message, 3}], fn ->
               start_supervised!({StartupRace, name: nil})
             end)

    sink = Solve.controller_pid(app, :sink)
    source = Solve.controller_pid(app, :source)
    assert %{left: %{value: 1}, right: %{value: 1}} = :sys.get_state(sink).dependencies
    bindings = :sys.get_state(app).targets.sink.bindings
    refute bindings.left.ref == bindings.right.ref
    Controller.dispatch(source, :set, 2)
    :sys.get_state(source)
    assert %{left: %{value: 2}, right: %{value: 2}} = :sys.get_state(sink).dependencies
  end

  test "ordinary singleton revisions visit only lifecycle consumers, not fixed sinks" do
    for {module, source, expected} <- [{Graph, :tick, 0}, {Fanout, :root, 2}] do
      app = start_supervised!({module, name: nil})
      pid = Solve.controller_pid(app, source)

      # Each visited spec needs the root once for its context, not snapshots
      # of the retained dependent before and after reconciliation.
      patterns = [{Solve.Runtime, :reconcile_source, 3}, {Solve.Runtime, :snapshot, 2}]

      assert {_, [^expected, ^expected]} =
               counts(patterns, fn ->
                 Controller.dispatch(pid, :set, 7)
                 :sys.get_state(pid)
                 :sys.get_state(app)
               end)

      if module == Fanout do
        for i <- 1..32 do
          sink = Solve.controller_pid(app, :"fixed_#{i}")
          assert :sys.get_state(sink).dependencies == %{left: %{value: 7}, right: %{value: 7}}
        end
      end
    end
  end

  test "same-instance singleton revisions do not rescan retained bindings" do
    entries = for id <- 1..32, do: {id, true}
    app = start_supervised!({Recollect, name: nil, params: entries})
    catalog = Solve.controller_pid(app, :catalog)
    before = :sys.get_state(app)
    patterns = [{Solve.Runtime, :sync_binding, 6}]

    collect = fn n, rows ->
      counts(patterns, fn ->
        Controller.dispatch(catalog, :set, {n, rows})
        :sys.get_state(catalog)
        :sys.get_state(app)
      end)
    end

    changed = List.replace_at(entries, 0, {1, [callbacks: %{tag: :new}]})
    assert {retained, [0]} = collect.(1, changed)
    assert :sys.get_state(retained.targets[{:rows, 1}].pid).callbacks == %{tag: :new}

    for {id, _} <- entries do
      target = {:rows, id}
      assert retained.targets[target].bindings === before.targets[target].bindings
      child = :sys.get_state(retained.targets[target].pid)
      assert child.dependencies.catalog.value === {1, changed}
    end

    assert {next, [2]} = collect.(2, [{0, true}, {1, :new} | tl(entries)])
    refute next.targets[{:rows, 1}].pid == retained.targets[{:rows, 1}].pid
    assert next.targets[{:rows, 0}].bindings.catalog.pid == catalog
    assert next.targets[{:rows, 1}].bindings.catalog.pid == catalog

    dynamic = start_supervised!({Fanout, name: nil})
    source = Solve.controller_pid(dynamic, :root)

    assert {_, [0]} =
             counts(patterns, fn ->
               Controller.dispatch(source, :set, 1)
               :sys.get_state(source)
               :sys.get_state(dynamic)
             end)

    assert :sys.get_state(Solve.controller_pid(dynamic, :constant)).dependencies.root.value == 1
  end

  test "a row revision visits only its own ordered aliases on retained targets" do
    app = start_supervised!({MixedBindings, name: nil})
    before = :sys.get_state(app)
    row = before.targets[{:rows, :one}].pid
    sink = before.targets.sink.pid

    patterns = [
      {Solve.Runtime, :sync_single_binding, 5},
      {Solve.Runtime, :sync_snapshot_binding, 5}
    ]

    change = fn value ->
      counts(patterns, fn ->
        Controller.dispatch(row, :set, value)
        :sys.get_state(row)
        :sys.get_state(app)
      end)
    end

    :sys.suspend(sink)

    try do
      {current, visits} = change.(1)
      assert visits == [0, 18]

      assert {:messages, [%DependencyUpdate{key: :left}, %DependencyUpdate{key: :right}]} =
               Process.info(sink, :messages)

      for id <- 1..16 do
        target = {:copies, id}
        record = current.targets[target]
        assert record.bindings.alias_32 === before.targets[target].bindings.alias_32
        assert record.bindings.other === before.targets[target].bindings.other
        assert :sys.get_state(record.pid).dependencies.view.items.one.value == 1
      end
    after
      :sys.resume(sink)
    end

    # The new child still installs all of its direct streams and startup seeds.
    {next, visits} = change.(2)
    assert visits == [32, 20]
    fresh = next.targets[{:copies, 17}]
    assert fresh.bindings.alias_32.pid == before.targets.tick.pid
    assert :sys.get_state(fresh.pid).dependencies.view.items.one.value == 2
    assert :sys.get_state(fresh.pid).dependencies.other.items.two.value == 0
  end

  test "a collection revision cannot reset or cancel an unrelated failed attachment" do
    app = start_supervised!({PendingWithRows, name: nil})
    source = Solve.controller_pid(app, :source)
    row = Solve.controller_pid(app, {:rows, :one})
    await(fn -> :sys.get_state(app).targets.sink.binding_retry.timer == nil end)
    retry = :sys.get_state(app).targets.sink.binding_retry
    assert retry.sources.source.pid == source
    Controller.dispatch(row, :set, 7)
    :sys.get_state(row)
    current = :sys.get_state(app).targets.sink
    assert current.binding_retry === retry
    assert :sys.get_state(source).state.attempts == 4
    assert :sys.get_state(current.pid).dependencies.view.items.one.value == 7
  end

  test "lifecycle consumers share exact projections but not callbacks across sources and versions" do
    patterns = [
      {Projected, :visible, 2},
      {Projected, :same?, 2},
      {Projected, :params, 1},
      {Projected, :copies, 1}
    ]

    {app, work} =
      counts(patterns, fn -> start_supervised!({Projected, name: nil, params: self()}) end)

    assert work == [8, 8, 2, 1]
    initial = :sys.get_state(app)
    assert_contexts(initial, 0)

    change = fn target, value ->
      pid = Solve.controller_pid(app, target)

      counts(patterns, fn ->
        Controller.dispatch(pid, :set, value)
        :sys.get_state(pid)
        :sys.get_state(app)
      end)
    end

    assert {tick, [0, 0, 2, 1]} = change.(:tick, 1)
    assert_contexts(tick, 1)
    assert {edited, [4, 8, 2, 1]} = change.({:rows, 1.0}, -1)
    assert_contexts(edited, 1)
    first = :sys.get_state(edited.targets.first.pid)
    assert first.dependencies.view.ids === [1, nil, false]
    assert first.dependencies.view === first.dependencies.copy
    assert first.dependencies.float.items[1.0].value == -1
    assert first.dependency_versions.view == edited.sources.rows.version
    assert first.dependency_versions.copy == edited.sources.rows.version
    assert first.dependency_versions.other == initial.sources.other.version

    assert {off, [0, 0, 2, 1]} = change.(:tick, 2)
    assert_contexts(off, 2)
    refute Map.has_key?(off.targets, :first)
    assert {other, [4, 0, 1, 0]} = change.({:other, :a}, -1)
    assert other.sources.other.version == edited.sources.rows.version
    assert_receive {:params, %{other: %{ids: [:b, :c, :d]}}}
    assert {restarted, [0, 0, 2, 1]} = change.(:tick, 3)
    assert_contexts(restarted, 3)
    refute restarted.targets.first.pid == initial.targets.first.pid
    assert :sys.get_state(restarted.targets.first.pid).dependencies.other.ids == [:b, :c, :d]

    layout = [{false, true}, {1.0, true}, {nil, true}, {1, true}]
    assert {reordered, [4, 8, 2, 1]} = change.(:catalog, layout)
    assert_contexts(reordered, 3)
    assert {replaced, [4, 8, 2, 1]} = change.(:catalog, List.replace_at(layout, 3, {1, :new}))
    assert_contexts(replaced, 3)
    refute replaced.sources.rows.routes[1] == reordered.sources.rows.routes[1]
    assert map_size(replaced.projections) == 4
  end

  @tag :capture_log
  test "filtered lifecycle contexts see both child removal and restart" do
    app = start_supervised!({Projected, name: nil, params: self()})
    initial = :sys.get_state(app)
    assert_contexts(initial, 0)
    Process.exit(initial.sources.rows.routes[false], :kill)
    assert_receive {:collect, %{view: %{ids: [1, 1.0, nil]}}}, 1_000
    assert_receive {:collect, %{view: %{ids: [1, 1.0, nil, false]}}}, 1_000
    current = :sys.get_state(app)
    refute current.sources.rows.routes[false] == initial.sources.rows.routes[false]
    first = :sys.get_state(current.targets.first.pid)
    assert first.dependencies.view === current.sources.rows.exposed_state
    assert first.dependency_versions.view == current.sources.rows.version
    assert map_size(current.projections) == 4
  end

  defp assert_contexts(state, tick) do
    visible =
      Collection.new(
        Enum.filter(state.sources.rows.exposed_state, fn {_, row} -> row.value >= 0 end)
      )

    other =
      Collection.new(
        Enum.filter(state.sources.other.exposed_state, fn {_, row} -> row.value >= 0 end)
      )

    assert_receive {:params,
                    %{
                      view: ^visible,
                      copy: ^visible,
                      other: ^other,
                      tick: %{value: ^tick},
                      integer: %{ids: [1]},
                      float: %{ids: [1.0]}
                    }}

    assert_receive {:params, %{view: ^visible, tick: %{value: ^tick}, integer: %{ids: [1]}}}
    assert_receive {:collect, %{view: ^visible, tick: %{value: ^tick}}}

    for id <- [:a, :b] do
      child = :sys.get_state(state.targets[{:copies, id}].pid)
      assert child.dependencies.view === visible
      assert child.dependency_versions.view == state.sources.rows.version
    end
  end

  test "retained literal singletons project only snapshot bindings due for delivery" do
    app = start_supervised!({Graph, name: nil})
    sink = Solve.controller_pid(app, :sum)
    patterns = [{Graph, :keep, 2}, {Graph, :positive, 2}, {Solve.Runtime, :dependency_message, 3}]

    set = fn target, value ->
      pid = Solve.controller_pid(app, target)
      Controller.dispatch(pid, :set, value)
      :sys.get_state(pid)
      :sys.get_state(app).sources.items.version
    end

    assert {initial, [0, 0, 0]} = counts(patterns, fn -> set.(:tick, 1) end)
    assert :sys.get_state(sink).dependencies.tick == %{value: 1}

    for {id, value, expected, work} <- [
          {3, 1, [3], [2, 12, 1]},
          {1, 2, [1, 3], [2, 12, 1]},
          {3, -1, [1], [2, 12, 1]},
          {3, -2, [1], [2, 2, 0]},
          {1, 3, [1], [2, 2, 0]}
        ] do
      assert {version, ^work} = counts(patterns, fn -> set.({:items, id}, value) end)
      assert version > initial
      state = :sys.get_state(sink)
      assert state.dependency_versions.items == version
      assert state.dependency_versions.positive == version
      assert state.dependencies.items.items[id].value == value
      assert state.dependencies.positive.ids == expected
    end

    assert {_, [0, 0, 0]} = counts(patterns, fn -> set.(:tick, 2) end)
    assert Solve.controller_pid(app, :sum) == sink
  end

  test "collection reduction can halt before fetching later IDs and supports suspended continuations" do
    # The deliberately incomplete tail detects eager fetching without timing assertions.
    collection = %Collection{ids: [:first, :unread], items: %{first: 1}}
    assert Enum.take(collection, 1) == [first: 1]

    assert Enumerable.reduce(collection, {:halt, :done}, fn _, _ -> flunk() end) ==
             {:halted, :done}

    valid = Collection.new([{1, nil}, {1.0, :float}, {:last, 3}])
    reducer = fn item, acc -> {:suspend, [item | acc]} end
    assert {:suspended, [], resume} = Enumerable.reduce(valid, {:suspend, []}, reducer)
    assert {:suspended, [{1, nil}], resume} = resume.({:cont, []})
    assert {:suspended, [{1.0, :float}, {1, nil}], resume} = resume.({:cont, [{1, nil}]})
    assert {:halted, :done} = resume.({:halt, :done})
    assert Enum.to_list(valid) === [{1, nil}, {1.0, :float}, {:last, 3}]
    assert Enum.count(valid) == 3
    assert Collection.delete(valid, :missing) === valid
  end

  test "external fanout constructs one common snapshot, without merging encoded or aliased subscriptions" do
    pid = start_supervised!({Item, params: true, solve_app: self(), generation: 1})

    subscribers =
      for _ <- 1..10,
          do:
            spawn(fn ->
              receive do
                :stop -> :ok
              end
            end)

    on_exit(fn -> Enum.each(subscribers, &send(&1, :stop)) end)
    Enum.each(subscribers, &Controller.subscribe(pid, &1))
    Controller.subscribe_dependency(pid, self(), :left)
    Controller.subscribe_dependency(pid, self(), :right)
    Controller.subscribe_with(pid, self(), fn value -> {:encoded, value} end)
    Controller.subscribe_with(pid, self(), fn _ -> nil end)

    assert {_, [1]} =
             counts([{Controller, :__snapshot__, 1}], fn ->
               Controller.dispatch(pid, :set, 1)
               :sys.get_state(pid)
             end)

    assert_receive %DependencyUpdate{key: :left, value: %{value: 1}, version: {1, 1}}
    assert_receive %DependencyUpdate{key: :right, value: %{value: 1}, version: {1, 1}}
    assert_receive {:encoded, %{value: 1}}
  end

  test "three failed bindings have one bounded retry chain even during repeated reconciliations" do
    app = start_supervised!({RetryGraph, name: nil})
    await(fn -> attempts(app) == [4, 4, 4] end)
    state = :sys.get_state(app)
    assert state.targets.sink.binding_retry.timer == nil

    for revision <- 1..10 do
      source = :sys.get_state(app).targets.a.snapshot
      send(app, Solve.Update.message(%{source | version: {elem(source.version, 0), revision}}))
      :sys.get_state(app)
    end

    assert attempts(app) == [4, 4, 4]
  end

  test "successful bindings survive other retries; canceled and obsolete retry messages do no work" do
    app = start_supervised!({RetryGraph, name: nil})
    state = :sys.get_state(app)
    retry = state.targets.sink.binding_retry
    generation = elem(state.targets.sink.snapshot.version, 0)
    a = state.targets.a.pid
    :sys.replace_state(a, &put_in(&1.state.accept?, true))
    await(fn -> attempts(app) == [2, 4, 4] end)
    send(app, {:retry_bindings, :sink, generation, retry.token, retry.attempt})
    send(app, {:retry_bindings, :sink, generation, make_ref(), 1})
    :sys.get_state(app)
    assert attempts(app) == [2, 4, 4]
    assert :sys.get_state(app).targets.sink.bindings.a.pid == a
  end

  test "pending reconciliations retain the retry token and do not add attachment attempts" do
    app = start_supervised!({RetryGraph, name: nil})

    :sys.replace_state(app, fn state ->
      retry = state.targets.sink.binding_retry
      Process.cancel_timer(retry.timer)
      before = Enum.map([:a, :b, :c], &:sys.get_state(state.targets[&1].pid).state.attempts)

      state =
        Enum.reduce(1..20, state, fn _, acc ->
          source = acc.targets.a.snapshot
          {generation, revision} = source.version
          message = Solve.Update.message(%{source | version: {generation, revision + 1}})
          {:noreply, next} = Solve.Runtime.handle_info(message, acc)
          next
        end)

      assert state.targets.sink.binding_retry === retry

      assert Enum.map([:a, :b, :c], &:sys.get_state(state.targets[&1].pid).state.attempts) ==
               before

      state
    end)
  end

  @tag :capture_log
  test "source replacement renews exhausted attachment work and fences the old chain" do
    app = start_supervised!({RetryGraph, name: nil})
    await(fn -> attempts(app) == [4, 4, 4] end)
    old = :sys.get_state(app)
    Process.exit(old.targets.a.pid, :kill)
    await(fn -> :sys.get_state(app).targets.a.pid != old.targets.a.pid end)
    current = :sys.get_state(app)
    refute current.targets.sink.binding_retry.token == old.targets.sink.binding_retry.token
    assert current.targets.sink.pid == old.targets.sink.pid
    retry = old.targets.sink.binding_retry

    send(
      app,
      {:retry_bindings, :sink, elem(old.targets.sink.snapshot.version, 0), retry.token, 1}
    )

    await(fn -> attempts(app) == [4, 7, 7] end)
  end

  test "unchanged live rows skip materialization without skipping callbacks or bindings" do
    entries = [{1, true}, {:off, false}, {1.0, true}]
    app = start_supervised!({Recollect, name: nil, params: entries})
    catalog = Solve.controller_pid(app, :catalog)
    original = Solve.subscribe_snapshot(app, :rows, self())
    assert original.exposed_state.ids === [1, 1.0]
    row = original.routes[1]

    collect = fn revision, entries ->
      counts([{Solve.Runtime, :materialize_item, 3}], fn ->
        Controller.dispatch(catalog, :set, {revision, entries})
        :sys.get_state(catalog)
        :sys.get_state(app).sources.rows
      end)
    end

    assert {^original, [0]} = collect.(1, entries)
    callbacks = [{:off, nil}, {1, [callbacks: %{tag: :updated}]}, {1.0, true}]
    assert {^original, [0]} = collect.(2, callbacks)
    state = :sys.get_state(row)
    assert state.callbacks == %{tag: :updated}
    assert state.dependencies.catalog.value === {2, callbacks}

    assert {reordered, [0]} = collect.(3, [{1.0, true}, {1, true}])
    assert reordered.exposed_state.ids === [1.0, 1]
    assert reordered.routes === original.routes
    assert {replaced, [1]} = collect.(4, [{1.0, true}, {1, :new}])
    assert replaced.exposed_state === reordered.exposed_state
    refute replaced.routes[1] == row
    assert replaced.routes[1.0] == original.routes[1.0]
    assert {stopped, [1]} = collect.(5, [{1.0, false}, {1, :new}])
    assert stopped.exposed_state.ids === [1]
    assert stopped.routes == %{1 => replaced.routes[1]}
  end

  test "a retained child compares params by value but keeps exact numeric IDs" do
    entries = [{1, 1}, {1.0, nil}]
    app = start_supervised!({Recollect, name: nil, params: entries})
    catalog = Solve.controller_pid(app, :catalog)
    before = :sys.get_state(app).sources.rows
    Controller.dispatch(catalog, :set, {1, [{1, 1.0}, {1.0, false}]})
    :sys.get_state(catalog)
    assert :sys.get_state(app).sources.rows === before
    assert before.exposed_state.ids === [1]
  end

  test "a mixed collection change touches only started, stopped and replaced rows" do
    entries = for id <- 1..32, do: {id, true}
    app = start_supervised!({Recollect, name: nil, params: entries})
    catalog = Solve.controller_pid(app, :catalog)
    before = Solve.subscribe_snapshot(app, :rows)
    Controller.dispatch(before.routes[7], :set, 42)
    :sys.get_state(before.routes[7])
    assert_receive %Solve.Message{payload: %{controller_name: :rows, version: {0, 2}}}

    # Remove 1, disable 2, replace 3 and start both false and 1.0, while
    # reordering the survivors. The disabled nil entry never starts.
    retained = Enum.reverse(Enum.drop(entries, 3))
    changed = [{false, true}, {2, false}, {3, :new}, {nil, nil}, {1.0, true} | retained]

    assert {snapshot, [5]} =
             counts([{Solve.Runtime, :materialize_item, 3}], fn ->
               Controller.dispatch(catalog, :set, {1, changed})
               :sys.get_state(catalog)
               :sys.get_state(app).sources.rows
             end)

    assert_receive %Solve.Message{payload: ^snapshot}
    assert snapshot.version == {0, 3}
    assert snapshot.exposed_state.ids === [false, 3, 1.0 | Enum.to_list(32..4//-1)]
    refute before.routes[3] == snapshot.routes[3]
    assert snapshot.exposed_state.items[7].value == 42
    assert Map.drop(snapshot.routes, [3, false, 1.0]) === Map.drop(before.routes, [1, 2, 3])
    ids = MapSet.new(snapshot.exposed_state.ids)
    assert MapSet.new(Map.keys(snapshot.routes)) === ids
    assert MapSet.new(Map.keys(snapshot.exposed_state.items)) === ids
  end

  test "duplicate IDs fail validation before starting any collection child" do
    Process.flag(:trap_exit, true)
    entries = [{1, true}, {1.0, true}, {1, false}]

    assert {{:error, {:duplicate_collected_id, :rows, 1}}, [1]} =
             counts([{Item, :init, 2}], fn -> Recollect.start_link(name: nil, params: entries) end)
  end

  @tag :capture_log
  test "a crashed row is removed before restart without rebuilding the survivors" do
    entries = [{1, true}, {1.0, true}]
    app = start_supervised!({Recollect, name: nil, params: entries})
    original = Solve.subscribe_snapshot(app, :rows, self())

    assert {_, [1]} =
             counts([{Solve.Runtime, :materialize_item, 3}], fn ->
               Process.exit(original.routes[1], :kill)
               assert_receive %Solve.Message{payload: %{controller_name: :rows} = stopped}, 1_000
               assert stopped.exposed_state.ids === [1.0]
               assert stopped.routes == %{1.0 => original.routes[1.0]}

               assert_receive %Solve.Message{payload: %{controller_name: :rows} = restarted},
                              1_000

               assert restarted.exposed_state === original.exposed_state
               assert restarted.routes[1.0] == original.routes[1.0]
               refute restarted.routes[1] == original.routes[1]
             end)
  end

  test "ordinary child revisions update one item without rematerializing the collection" do
    app = start_supervised!({Graph, name: nil})
    before = Solve.subscribe_snapshot(app, :items, self())
    child = Solve.controller_pid(app, {:items, 1})

    assert {_, [0]} =
             counts([{Solve.Runtime, :materialize_item, 3}], fn ->
               Controller.dispatch(child, :set, 1.0)
               :sys.get_state(child)
               :sys.get_state(app)
             end)

    after_update = Solve.subscribe_snapshot(app, :items, self())
    assert after_update.routes === before.routes
    assert after_update.exposed_state.ids === before.exposed_state.ids
    assert after_update.exposed_state.items[1].value === 1.0

    assert Map.delete(after_update.exposed_state.items, 1) ===
             Map.delete(before.exposed_state.items, 1)
  end

  defp accept_rows(app, builds) do
    assert_receive %Solve.Message{payload: %{app: ^app, controller_name: :rows} = update} =
                     message,
                   1_000

    assert {%{^app => %{collections: [:rows]}}, [^builds]} =
             counts([{Lookup, :direct_events, 2}], fn -> Lookup.handle_message(message) end)

    installed = Lookup.collection(app, :rows)
    assert installed.ids === update.exposed_state.ids

    for {id, item} <- update.exposed_state.items do
      events = Map.new(update.events, &{&1, {update.routes[id], {:solve_event, &1}}})
      assert installed.items[id] === Map.put(item, :events_, events)
    end

    installed
  end

  defp attempts(app) do
    state = :sys.get_state(app)
    Enum.map([:a, :b, :c], &:sys.get_state(state.targets[&1].pid).state.attempts)
  end

  defp counts(patterns, fun) do
    Enum.each(patterns, fn {module, _, _} = pattern ->
      Code.ensure_loaded!(module)
      assert :erlang.trace_pattern(pattern, true, [:local, :call_count]) == 1
    end)

    try do
      result = fun.()

      counts =
        Enum.map(patterns, fn pattern ->
          {:call_count, count} = :erlang.trace_info(pattern, :call_count)
          count
        end)

      {result, counts}
    after
      Enum.each(patterns, &:erlang.trace_pattern(&1, false, [:local, :call_count]))
    end
  end

  defp await(fun, left \\ 200)
  defp await(fun, 0), do: assert(fun.())

  defp await(fun, left) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(5)
          await(fun, left - 1)
        )
  end
end
