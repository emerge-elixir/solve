defmodule Solve.OptimizationTest do
  use ExUnit.Case, async: false

  alias Solve.{Collection, Controller, ControllerSpec, DependencyGraph, DependencyUpdate, Lookup}

  defmodule Item do
    use Solve.Controller, events: [:set]
    @impl true
    def init(_params, _dependencies), do: %{value: 0}
    def set(value, state), do: %{state | value: value}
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
    assert :sys.get_state(macro).exposed_state.value == 1
    send(macro, DependencyUpdate.replace(nil, :source, 1))
    assert :sys.get_state(macro).exposed_state.value == 2
    super = start_supervised!({SuperHook, params: true})
    assert :sys.get_state(super).exposed_state.value == 0
    send(super, DependencyUpdate.replace(nil, :special, true))
    assert :sys.get_state(super).exposed_state.value == 42

    late = start_supervised!({LateHook, params: true})
    assert :sys.get_state(late).exposed_state.value == 1
    send(late, DependencyUpdate.replace(nil, :source, 1))
    assert :sys.get_state(late).exposed_state.value == 2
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

  test "Lookup preserves event bindings across edits, reorders and continuous replacement" do
    entries = [{1, true}, {1.0, true}, {2, true}]
    app = start_supervised!({Recollect, name: nil, params: entries})
    catalog = Solve.TestRuntime.worker(app, :catalog)
    original = Lookup.collection(app, :rows)
    row = Solve.TestRuntime.worker(app, {:rows, 1})
    Controller.dispatch(row, :set, 7)
    edited = accept_rows(app)
    assert edited.items[1].value == 7
    assert edited.items[1].events_ == original.items[1].events_

    Controller.dispatch(catalog, :set, {1, Enum.reverse(entries)})
    reordered = accept_rows(app)
    assert reordered.ids === [2, 1.0, 1]
    assert reordered.items === edited.items

    Controller.dispatch(catalog, :set, {2, [{2, true}, {1.0, :replacement}, {1, true}]})
    replaced = accept_rows(app)
    assert replaced.items[1.0].events_ == original.items[1.0].events_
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
    {manager, 1, ref} = initial.event_route[1]
    assert current.items[1].events_.reset == {manager, {:solve_event, {1, ref, :reset}}}
    assert Lookup.handle_message(Solve.Update.message(initial)) == %{}

    invalid = put_in(changed.exposed_state.items[2], %{events_: %{}})
    next = %{invalid | version: {generation, revision + 2}}

    assert_raise ArgumentError, ~r/reserves :events_/, fn ->
      Lookup.handle_message(Solve.Update.message(next))
    end

    assert Lookup.collection(app, :rows) === current

    missing = %{
      changed
      | version: next.version,
        routes: Map.delete(changed.routes, 1),
        event_route: Map.delete(changed.event_route, 1)
    }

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
    Controller.dispatch(Solve.TestRuntime.worker(app, {:rows, 1.0}), :set, 7)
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

  test "a retained child compares params by value but keeps exact numeric IDs" do
    entries = [{1, 1}, {1.0, nil}]
    app = start_supervised!({Recollect, name: nil, params: entries})
    catalog = Solve.TestRuntime.worker(app, :catalog)
    before = Solve.subscribe_snapshot(app, :rows)
    Controller.dispatch(catalog, :set, {1, [{1, 1.0}, {1.0, false}]})
    :sys.get_state(catalog)
    Solve.TestRuntime.settle(app)
    assert Solve.subscribe_snapshot(app, :rows) === before
    assert before.exposed_state.ids === [1]
  end

  @tag :capture_log
  test "invalid entries fail validation before starting any collection child" do
    Process.flag(:trap_exit, true)
    prefix = [{1, true}, {1.0, true}, {nil, false}]

    for {entries, error} <- [
          {prefix ++ [{1, false}], {:duplicate_collected_id, :rows, 1}},
          {prefix ++ [{nil, true}], {:duplicate_collected_id, :rows, nil}},
          {prefix ++ [{2, [callbacks: 1]}], {:invalid_callbacks, :rows, 1}},
          {prefix ++ [:bad], {:invalid_collect_entry, :rows, :bad}},
          {:bad, {:invalid_collect_result, :rows, :bad}}
        ] do
      # Only the catalog itself should start.
      assert {{:error, ^error}, [1]} =
               counts([{Item, :init, 2}], fn ->
                 Recollect.start_link(name: nil, params: entries)
               end)
    end
  end

  defp accept_rows(app) do
    assert_receive %Solve.Message{payload: %{app: ^app, controller_name: :rows}} =
                     message,
                   1_000

    assert %{^app => %{collections: [:rows]}} = Lookup.handle_message(message)

    installed = Lookup.collection(app, :rows)
    snapshot = Solve.subscribe_snapshot(app, :rows)
    assert installed.ids === snapshot.exposed_state.ids

    for {id, item} <- snapshot.exposed_state.items do
      {pid, ^id, ref} = snapshot.event_route[id]
      events = Map.new(snapshot.events, &{&1, {pid, {:solve_event, {id, ref, &1}}}})
      assert installed.items[id] === Map.put(item, :events_, events)
    end

    installed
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
end
