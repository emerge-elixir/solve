defmodule Solve.AuditRegressionTest do
  use ExUnit.Case, async: false

  alias Solve.Collection

  defmodule Value do
    use Solve.Controller, events: [:set]
    @impl true
    def init(params, _dependencies), do: Map.take(params, [:value])
    def set(value), do: %{value: value}
  end

  defmodule Projection do
    use Solve.Controller
    @impl true
    def init(_params, _deps), do: make_ref()
    @impl true
    def expose(identity, %{items: items}, _params) do
      %{identity: identity, values: Enum.map(items, fn {_, item} -> item.value end)}
    end
  end

  defmodule Chain do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :driver, module: Value, params: %{value: 1}),
        controller!(
          name: :middle,
          module: Value,
          dependencies: [:driver],
          params: fn %{dependencies: %{driver: value}} -> value end
        ),
        controller!(
          name: :leaf,
          module: Value,
          dependencies: [:middle],
          params: fn %{dependencies: %{middle: value}} -> value end
        )
      ]
    end
  end

  defmodule Diamond do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :root, module: Value, params: %{value: 0}),
        controller!(
          name: :left,
          module: Value,
          dependencies: [:root],
          params: & &1.dependencies.root
        ),
        controller!(
          name: :right,
          module: Value,
          dependencies: [:root],
          params: & &1.dependencies.root
        ),
        controller!(
          name: :join,
          module: Value,
          dependencies: [:left, :right],
          params: fn %{dependencies: %{left: left, right: right}} ->
            %{value: left.value + right.value}
          end
        )
      ]
    end
  end

  defmodule Items do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :catalog, module: Value, params: %{value: [{1, %{value: false}}]}),
        controller!(
          name: :items,
          module: Value,
          variant: :collection,
          dependencies: [:catalog],
          collect: fn %{dependencies: %{catalog: %{value: entries}}} -> entries end
        ),
        controller!(
          name: :projection,
          module: Projection,
          dependencies: [items: collection(:items, fn _, item -> item.value end)]
        )
      ]
    end
  end

  defmodule Probe do
    use Solve.Controller
    @impl true
    def init(params, _deps) do
      [supervisor | _] = Process.get(:"$ancestors")
      send(params.test_pid, {:probe_started, params.name, self(), supervisor})

      case params.mode do
        :fail ->
          raise "initialization failed"

        :hang ->
          receive do
            :finish -> %{value: true}
          end

        :ok ->
          %{value: true}
      end
    end
  end

  defmodule Startup do
    use Solve
    @impl true
    def controllers do
      [
        controller!(
          name: :first,
          module: Probe,
          params: fn %{app_params: params} -> Map.merge(params, %{name: :first, mode: :ok}) end
        ),
        controller!(
          name: :second,
          module: Probe,
          start_timeout: 100,
          dependencies: [:first],
          params: fn %{app_params: params} -> Map.put(params, :name, :second) end
        )
      ]
    end
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  test "a diamond join exposes both eager replacements in order" do
    app = start_app(Diamond)
    initial = Solve.subscribe_snapshot(app, :join)
    assert initial.exposed_state == %{value: 0}
    set_and_wait(Solve.TestRuntime.worker(app, :root), 1)

    # The first branch changes the sum to 1; visiting the second changes it
    # again. Skipping the first loses a lifecycle event; skipping the second
    # leaves the join stale.
    [intermediate, final] =
      for expected <- [1, 2] do
        assert_receive %Solve.Message{
          payload: %Solve.Update{app: ^app, controller_name: :join} = update
        }

        assert update.exposed_state == %{value: expected}
        update
      end

    assert initial.version < intermediate.version and intermediate.version < final.version
    assert initial.pid != intermediate.pid and intermediate.pid != final.pid
    assert Solve.TestRuntime.worker(app, :join) == final.pid
    assert Solve.subscribe(app, :join) == %{value: 2}
  end

  test "queued updates from replaced controllers cannot regress the graph" do
    app = start_app(Chain)
    driver = Solve.TestRuntime.worker(app, :driver)
    middle = Solve.TestRuntime.worker(app, :middle)

    suspended(Solve.TestRuntime.manager(app, :middle), fn ->
      set_and_wait(driver, 2)
      :sys.get_state(Solve.TestRuntime.manager(app, :driver))
      set_and_wait(middle, 999)
    end)

    Solve.TestRuntime.settle(app)
    refute Solve.TestRuntime.worker(app, :middle) == middle
    assert Solve.subscribe(app, :middle) == %{value: 2}
    eventually(fn -> Solve.subscribe(app, :leaf) == %{value: 2} end)
  end

  test "rapid filter changes never expose an invalid collection or restart the dependent" do
    app = start_app(Items)
    projection = Solve.TestRuntime.worker(app, :projection)
    monitor = Process.monitor(projection)
    original = Solve.subscribe(app, :projection)
    child = Solve.TestRuntime.worker(app, {:items, 1})

    suspended(Solve.TestRuntime.manager(app, :items), fn ->
      set_and_wait(child, true)
      set_and_wait(child, false)
    end)

    eventually(fn -> Solve.subscribe(app, :items).items[1].value === false end)
    Solve.TestRuntime.settle(app)
    assert Solve.subscribe(app, :projection) == original
    refute_receive {:DOWN, ^monitor, :process, ^projection, _}, 50
  end

  @tag :capture_log
  test "a subscribe queued before target exit does not kill the app" do
    app = start_app(Chain)
    child = Solve.TestRuntime.worker(app, :driver)
    parent = self()

    suspended(app, fn ->
      spawn(fn ->
        result =
          try do
            Solve.subscribe(app, :driver, parent)
          catch
            :exit, reason -> {:exit, reason}
          end

        send(parent, {:subscription_result, result})
      end)

      eventually(fn ->
        {:messages, messages} = Process.info(app, :messages)
        Enum.any?(messages, &match?({:"$gen_call", _, {:subscribe, :driver, ^parent}}, &1))
      end)

      monitor = Process.monitor(child)
      Process.exit(child, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^child, :killed}
    end)

    assert_receive {:subscription_result, result}, 2_000
    refute match?({:exit, _}, result)
    assert Process.alive?(app)
    eventually(fn -> Solve.TestRuntime.worker(app, :driver) not in [nil, child] end)
  end

  test "normal app shutdown owns and stops every controller" do
    app = start_app(Chain)
    children = Enum.map([:driver, :middle, :leaf], &Solve.TestRuntime.worker(app, &1))
    monitors = Enum.map(children, &{Process.monitor(&1), &1})
    on_exit(fn -> Enum.each(children, &Process.exit(&1, :kill)) end)
    GenServer.stop(app)

    for {ref, pid} <- monitors do
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
    end
  end

  test "lookup resolves named app restarts rather than reusing a dead instance" do
    name = __MODULE__.Named
    first = start_app(Chain, name: name)
    assert Solve.Lookup.solve(name, :driver).value == 1
    GenServer.stop(first, :shutdown)
    second = start_app(Chain, name: name)
    set_and_wait(Solve.TestRuntime.worker(second, :driver), 7)
    Solve.TestRuntime.settle(second)
    assert Solve.Lookup.solve(name, :driver).value == 7
    {pid, _} = Solve.Lookup.event(Solve.Lookup.solve(name, :driver), :set)
    assert pid == Solve.TestRuntime.manager(second, :driver)
  end

  test "collection identity and membership use exact comparisons" do
    collection = Collection.empty() |> Collection.put(1, :integer) |> Collection.put(1.0, :float)
    assert Collection.delete(collection, 1.0) == %Collection{ids: [1], items: %{1 => :integer}}
    refute Enum.member?(Collection.empty(), {:absent, nil})
    refute Enum.member?(Collection.put(Collection.empty(), :key, 1), {:key, 1.0})
    assert Enum.member?(Collection.put(Collection.empty(), :key, nil), {:key, nil})
  end

  test "reorder rejects missing, duplicate and omitted ids at the boundary" do
    collection = Collection.put(Collection.empty(), :a, %{})

    for ids <- [[:missing], [:a, :a], []] do
      assert_raise ArgumentError, fn -> Collection.reorder(collection, ids) end
    end
  end

  test "collection subscriptions receive exact numeric value changes" do
    app = start_app(Items)
    catalog = Solve.TestRuntime.worker(app, :catalog)
    set_and_wait(catalog, [{1, %{value: 1}}])
    Solve.TestRuntime.settle(app)
    eventually(fn -> Solve.subscribe(app, :items).items[1].value === 1 end)
    flush_updates()
    set_and_wait(Solve.TestRuntime.worker(app, {:items, 1}), 1.0)

    assert_receive %Solve.Message{
                     payload: %Solve.Update{
                       controller_name: :items,
                       exposed_state: {:item, 1, %{value: value}}
                     }
                   },
                   1_000

    assert value === 1.0
  end

  test "pre-populated bindings cannot hide self or unknown graph edges" do
    for {source, reason} <- [
          a: {:self_dependency, :a},
          missing: {:unknown_dependency, :a, :missing}
        ] do
      spec =
        Solve.ControllerSpec.controller!(
          name: :a,
          module: Value,
          dependency_bindings: [%{key: :dep, source: source, kind: :single, filter: nil}]
        )

      assert Solve.DependencyGraph.compile([spec]) == {:error, reason}
    end
  end

  test "warm singleton and collection lookups make no directory calls" do
    app = start_app(Items)
    Solve.Lookup.solve(app, :catalog)
    Solve.Lookup.collection(app, :items)
    :sys.statistics(app, true)

    for _ <- 1..20 do
      assert Solve.Lookup.solve(app, :catalog).value != nil
      assert Solve.Lookup.collection(app, :items).ids == [1]
    end

    {:ok, statistics} = :sys.statistics(app, :get)
    assert statistics[:messages_in] == 0
    assert statistics[:messages_out] == 0
  end

  test "collection-only lookup keeps its logical route on same-value child replacement" do
    app = start_app(Items)
    initial = Solve.Lookup.collection(app, :items)
    old = Solve.Lookup.event(initial.items[1], :set)
    previous = Solve.TestRuntime.worker(app, {:items, 1})
    set_and_wait(Solve.TestRuntime.worker(app, :catalog), [{1, %{value: false, token: :new}}])

    assert_receive %Solve.Message{payload: %Solve.Update{controller_name: :items}} = update
    assert Solve.Lookup.handle_message(update) != %{}
    next = Solve.Lookup.collection(app, :items)
    assert Map.drop(next.items[1], [:events_]) == Map.drop(initial.items[1], [:events_])
    assert Solve.Lookup.event(next.items[1], :set) == old
    refute previous == Solve.TestRuntime.worker(app, {:items, 1})
  end

  test "lookup rejects old versions and versionless overwrites of runtime refs" do
    app = start_app(Chain)
    assert Solve.Lookup.solve(app, :driver).value == 1
    old = Solve.subscribe_snapshot(app, :driver)
    set_and_wait(old.pid, 2)

    assert_receive %Solve.Message{
                     payload: %Solve.Update{controller_name: :driver, exposed_state: %{value: 2}}
                   } = update

    assert Solve.Lookup.handle_message(update) != %{}
    assert Solve.Lookup.handle_message(Solve.Update.message(old)) == %{}
    assert Solve.Lookup.handle_message(Solve.Message.update(app, :driver, %{value: 999})) == %{}
    assert Solve.Lookup.solve(app, :driver).value == 2
  end

  test "managed dependencies ignore older revisions, generations and unversioned messages" do
    {:ok, controller} =
      Value.start_link(
        solve_app: self(),
        params: %{value: 0},
        generation: 10,
        dependencies: %{source: %{value: 1}},
        dependency_versions: %{source: {4, 1}}
      )

    on_exit(fn -> Process.exit(controller, :kill) end)
    send(controller, Solve.DependencyUpdate.replace(self(), :source, %{value: 2}, {5, 0}))

    for version <- [{4, 99}, {5, 0}, nil] do
      send(controller, Solve.DependencyUpdate.replace(self(), :source, %{value: 999}, version))
    end

    assert :sys.get_state(controller).dependencies.source == %{value: 2}
    send(controller, Solve.DependencyUpdate.replace(self(), :source, %{value: 3}, {5, 1}))
    assert :sys.get_state(controller).dependencies.source == %{value: 3}
  end

  test "slow live subscriptions wait for the worker without blocking the manager or restarting" do
    app = start_app(Chain)
    driver = Solve.TestRuntime.worker(app, :driver)
    subscriber = self()

    task =
      suspended(driver, fn ->
        task = Task.async(fn -> Solve.subscribe(app, :driver, subscriber) end)

        eventually(fn ->
          Solve.TestRuntime.subscribers(app)[:driver] == MapSet.new([subscriber])
        end)

        assert Task.yield(task, 0) == nil
        assert Solve.TestRuntime.worker(app, :driver) == driver
        assert Solve.TestRuntime.state(app, :driver).restart_history == %{}
        task
      end)

    assert Task.await(task) == %{value: 1}

    flush_updates()
    set_and_wait(driver, 2)

    assert_receive %Solve.Message{
      payload: %Solve.Update{controller_name: :driver, exposed_state: %{value: 2}}
    }
  end

  @tag :capture_log
  test "forced app death cleans up an unresponsive child through its supervisor" do
    app = start_app(Chain)
    supervisor = Solve.TestRuntime.manager(app, :driver)
    driver = Solve.TestRuntime.worker(app, :driver)
    child_ref = Process.monitor(driver)
    supervisor_ref = Process.monitor(supervisor)
    :sys.suspend(driver)
    Process.exit(app, :kill)
    assert_receive {:DOWN, ^child_ref, :process, ^driver, _}, 3_000
    assert_receive {:DOWN, ^supervisor_ref, :process, ^supervisor, _}, 3_000
  end

  test "collection churn retains only live targets and requested subscriptions" do
    app = start_app(Items)
    catalog = Solve.TestRuntime.worker(app, :catalog)
    assert Solve.subscribe(app, {:items, :future}) == nil

    for id <- 1..1_000 do
      set_and_wait(catalog, [{id, %{value: false}}])
      eventually(fn -> Solve.subscribe(app, :items).ids == [id] end)
    end

    set_and_wait(catalog, [])
    eventually(fn -> Solve.subscribe(app, :items).ids == [] end)
    Solve.TestRuntime.settle(app)
    state = Solve.TestRuntime.state(app, :items)
    assert state.targets == %{}
    assert state.workers == %{}
    assert state.restart_history == %{}
    assert Map.keys(state.subscribers) |> Enum.sort() == [:items, {:items, :future}]
    assert :ets.info(state.stream.table, :size) == 2

    # The guard consumes worker DOWNs independently of manager settlement.
    # Only the permanent catalog and projection should still be registered.
    {guard, table} = :sys.get_state(app).lifetime
    projection = Solve.TestRuntime.worker(app, :projection)
    eventually(fn -> :ets.info(table, :size) == 2 end)
    assert {:monitors, monitors} = Process.info(guard, :monitors)
    assert Enum.sort(monitors) == Enum.sort([{:process, catalog}, {:process, projection}])

    set_and_wait(catalog, [{:future, %{value: true}}])

    assert_receive %Solve.Message{
      payload: %Solve.Update{controller_name: {:items, :future}, exposed_state: %{value: true}}
    }
  end

  test "subscriber death removes empty target registration buckets" do
    app = start_app(Items)

    subscriber =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    Solve.subscribe(app, {:items, :missing}, subscriber)
    send(subscriber, :stop)
    eventually(fn -> Solve.TestRuntime.subscribers(app) == %{} end)
    assert Solve.TestRuntime.state(app, :items).subscriber_monitors == %{}
  end

  @tag :capture_log
  test "recent restart history survives target removal and expires while idle" do
    app = start_app(Items)
    child = Solve.TestRuntime.worker(app, {:items, 1})
    Process.exit(child, :kill)
    eventually(fn -> Solve.TestRuntime.worker(app, {:items, 1}) not in [nil, child] end)
    set_and_wait(Solve.TestRuntime.worker(app, :catalog), [])
    eventually(fn -> Solve.subscribe(app, :items).ids == [] end)
    manager = Solve.TestRuntime.manager(app, :items)
    state = :sys.get_state(manager)
    assert length(state.restart_history[{:items, 1}]) == 1
    assert is_reference(state.restart_timer)

    # Age only timestamps, then exercise the same callback used by the idle timer.
    :sys.replace_state(manager, fn state ->
      put_in(state.restart_history[{:items, 1}], [System.monotonic_time(:millisecond) - 5_001])
    end)

    send(manager, :prune_restart_history)
    assert :sys.get_state(manager).restart_history == %{}
  end

  @tag :capture_log
  test "removing and recreating a collection ID cannot evade its restart budget" do
    app = start_app(Items)
    ref = Process.monitor(app)
    catalog = Solve.TestRuntime.worker(app, :catalog)

    for _ <- 1..3 do
      child = Solve.TestRuntime.worker(app, {:items, 1})
      Process.exit(child, :kill)
      eventually(fn -> Solve.TestRuntime.worker(app, {:items, 1}) not in [nil, child] end)
      set_and_wait(catalog, [])
      eventually(fn -> Solve.subscribe(app, :items).ids == [] end)
      set_and_wait(catalog, [{1, %{value: false}}])
      eventually(fn -> is_pid(Solve.TestRuntime.worker(app, {:items, 1})) end)
    end

    Process.exit(Solve.TestRuntime.worker(app, {:items, 1}), :kill)

    assert_receive {:DOWN, ^ref, :process, ^app,
                    {:controller_restart_limit_exceeded, {:items, 1}, :killed}},
                   2_000
  end

  test "graph canonicalization is idempotent and rejects inconsistent or cyclic bindings" do
    import Solve.ControllerSpec
    a = controller!(name: :a, module: Value)
    b = controller!(name: :b, module: Value, dependencies: [:a])
    assert {:ok, normalized} = Solve.ControllerSpec.validate(b)
    assert Solve.ControllerSpec.validate(normalized) == {:ok, normalized}

    assert {:error, {:inconsistent_dependency_sources, :b}} =
             Solve.ControllerSpec.validate(%{normalized | dependencies: [:wrong]})

    circular = %{a | dependency_bindings: [%{key: :b, source: :b, kind: :single, filter: nil}]}
    assert {:error, {:cycle, _}} = Solve.DependencyGraph.compile([circular, normalized])
  end

  test "dispatch requires four arguments for an explicit app and preserves implicit atom payloads" do
    name = __MODULE__.DispatchApp
    app = start_app(Chain, name: name)
    assert_raise ArgumentError, ~r/dispatch\/4/, fn -> Solve.dispatch(app, :driver, :set) end

    for server <- [app, name, {name, node()}] do
      assert Solve.dispatch(server, :driver, :set, 2) == :ok
    end

    eventually(fn -> Solve.subscribe(app, :driver) == %{value: 2} end)
    Process.put(:solve_app, app)

    try do
      assert Solve.dispatch(:driver, :set, :atom_payload) == :ok
      eventually(fn -> Solve.subscribe(app, :driver) == %{value: :atom_payload} end)
      assert Solve.dispatch(:driver, :set) == :ok
      eventually(fn -> Solve.subscribe(app, :driver) == %{value: %{}} end)
    after
      Process.delete(:solve_app)
    end

    assert Solve.dispatch(app, :missing, :set, %{}) == :ok
  end

  test "bulk collections and operation sequences preserve exact ordered keys" do
    assert_raise ArgumentError, fn -> Collection.new(a: 1, a: 2) end
    entries = for id <- [1, 1.0, nil, false, :a, {:tuple, 1}], do: {id, %{id: id}}
    initial = Collection.new(entries)
    assert Collection.to_list(initial) === entries

    Enum.reduce(1..100, initial, fn step, collection ->
      id = Enum.at(initial.ids, rem(step, length(initial.ids)))
      next = collection |> Collection.delete(id) |> Collection.put(id, %{step: step})
      next = Collection.reorder(next, Enum.reverse(next.ids))
      assert MapSet.new(next.ids) == MapSet.new(Map.keys(next.items))
      assert length(next.ids) == map_size(next.items)
      assert Enum.to_list(next) == Enum.map(next.ids, &{&1, Map.fetch!(next.items, &1)})
      next
    end)
  end

  @tag :capture_log
  test "partial startup failure releases already started children" do
    assert {:error, {:controller_restart_limit_exceeded, :second, _}} =
             Startup.start_link(name: nil, params: %{test_pid: self(), mode: :fail})

    assert_receive {:probe_started, :first, first, supervisor}
    eventually(fn -> not Process.alive?(first) and not Process.alive?(supervisor) end)

    for _ <- 1..4 do
      assert_receive {:probe_started, :second, failed, second_manager}
      refute Process.alive?(second_manager)
      refute Process.alive?(failed)
    end
  end

  @tag :capture_log
  test "owner death during initialization is bounded by the startup timeout" do
    parent = self()
    name = __MODULE__.Starting

    spawn(fn ->
      Process.flag(:trap_exit, true)

      Startup.start_link(
        name: name,
        params: %{test_pid: parent, mode: :hang}
      )
    end)

    assert_receive {:probe_started, :first, first, supervisor}
    assert_receive {:probe_started, :second, second, second_manager}
    refute second_manager == supervisor
    owner = Process.whereis(name)
    assert is_pid(owner)
    ref = Process.monitor(supervisor)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^supervisor, _}, 2_000
    refute Process.alive?(first)
    eventually(fn -> not Process.alive?(second_manager) and not Process.alive?(second) end)
  end

  test "lookup monitor forwarding and cleanup discard retired refs only" do
    app = start_app(Chain)
    unrelated = Process.monitor(self())
    Solve.Lookup.solve(app, :driver)
    GenServer.stop(app)
    assert_receive {:solve_lookup_down, _, :process, ^app, _} = down
    assert Solve.Lookup.handle_message(down) == %{}
    assert Solve.Lookup.handle_message(down) == %{}
    assert Solve.Lookup.cleanup() == :ok
    assert catch_exit(Solve.Lookup.solve(app, :driver))
    assert Process.demonitor(unrelated)
    assert Solve.Lookup.handle_message(Solve.Message.update(app, :driver, %{value: 999})) == %{}
  end

  test "global and via names resolve to canonical app instances" do
    registry = __MODULE__.Registry
    start_supervised!({Registry, keys: :unique, name: registry})

    for name <- [{:global, {__MODULE__, make_ref()}}, {:via, Registry, {registry, :app}}] do
      app = start_app(Chain, name: name)
      assert Solve.Lookup.solve(name, :driver).value == 1
      assert Solve.dispatch(name, :driver, :set, 4) == :ok
      eventually(fn -> Solve.subscribe(app, :driver).value == 4 end)

      assert_receive %Solve.Message{
                       payload: %Solve.Update{
                         app: ^app,
                         controller_name: :driver,
                         exposed_state: %{value: 4}
                       }
                     } = update

      Solve.Lookup.handle_message(update)
      assert Solve.Lookup.solve(name, :driver) == Solve.Lookup.solve(app, :driver)
    end
  end

  test "mixed replacement, filtering, subscriptions and named restart converge without leaks" do
    name = __MODULE__.Stress
    app = start_app(Items, name: name)
    catalog = Solve.TestRuntime.worker(app, :catalog)
    identity = Solve.subscribe(app, :projection).identity
    Solve.Lookup.collection(name, :items)
    Solve.Lookup.solve(name, {:items, 1})

    for step <- 1..20 do
      old_child = Solve.TestRuntime.worker(app, {:items, 1})
      value = rem(step, 2) == 0
      entries = [{1, %{value: value, token: step}}, {step + 1, %{value: false}}]

      suspended(Solve.TestRuntime.manager(app, :items), fn ->
        set_and_wait(catalog, entries)
        :sys.get_state(Solve.TestRuntime.manager(app, :catalog))
        set_and_wait(old_child, :obsolete)
      end)

      eventually(fn -> Solve.TestRuntime.worker(app, {:items, 1}) != old_child end)
      Solve.TestRuntime.settle(app)
      assert Solve.subscribe(app, :items).items[1].value === value

      eventually(fn ->
        Solve.subscribe(app, :projection).values == if(value, do: [true], else: [])
      end)

      consume_lookup_updates()
      assert Solve.Lookup.collection(name, :items).ids == [1, step + 1]
      assert Solve.Lookup.solve(name, {:items, 1}).value === value
      assert Solve.subscribe(app, :projection).identity == identity
      assert map_size(Solve.TestRuntime.targets(app)) == 4
    end

    old_update = Solve.subscribe_snapshot(app, {:items, 1})
    children = Enum.map(Solve.TestRuntime.targets(app), fn {_, record} -> record.pid end)
    GenServer.stop(app)
    assert Enum.all?(children, &(not Process.alive?(&1)))
    replacement = start_app(Items, name: name)
    assert Solve.Lookup.collection(name, :items).ids == [1]
    assert Solve.Lookup.handle_message(Solve.Update.message(old_update)) == %{}
    assert Solve.Lookup.solve(name, {:items, 1}).value == false

    {manager, 1, ref} = Solve.subscribe_snapshot(replacement, {:items, 1}).event_route
    assert manager == Solve.TestRuntime.manager(replacement, :items)

    assert Solve.Lookup.event(Solve.Lookup.solve(name, {:items, 1}), :set) ==
             {manager, {:solve_event, {1, ref, :set}}}
  end

  defp consume_lookup_updates do
    receive do
      %Solve.Message{} = message ->
        Solve.Lookup.handle_message(message)
        consume_lookup_updates()

      {:solve_lookup_down, _, :process, _, _} = message ->
        Solve.Lookup.handle_message(message)
        consume_lookup_updates()
    after
      0 -> :ok
    end
  end

  defp start_app(module, opts \\ []) do
    {:ok, app} = module.start_link(Keyword.put_new(opts, :name, nil))

    on_exit(fn ->
      try do
        GenServer.stop(app, :shutdown)
      catch
        :exit, _ -> :ok
      end
    end)

    app
  end

  defp set_and_wait(pid, value) do
    Solve.Controller.dispatch(pid, :set, value)
    :sys.get_state(pid)
  end

  defp suspended(pid, fun) do
    :sys.suspend(pid)

    try do
      fun.()
    after
      if Process.alive?(pid), do: :sys.resume(pid)
    end
  end

  defp eventually(fun, attempts \\ 100)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, attempts) do
    if fun.() do
      :ok
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end

  defp flush_updates do
    receive do
      %Solve.Message{} -> flush_updates()
    after
      0 -> :ok
    end
  end
end
