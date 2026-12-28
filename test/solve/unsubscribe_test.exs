defmodule Solve.UnsubscribeFixture do
  import ExUnit.Assertions
  import ExUnit.Callbacks
  alias Solve.Controller

  defmodule Value do
    use Solve.Controller, events: [:set, :run]
    @impl true
    def init(params, _dependencies), do: %{value: params}
    def set(value), do: %{value: value}

    def run(fun, state) do
      fun.()
      state
    end

    # Used to create an indirect synchronous call cycle without changing runtime code.
    @impl true
    def handle_call(:barrier, _from, state), do: {:reply, :ok, state}
  end

  defmodule Projection do
    use Solve.Controller
    @impl true
    def init(_params, _dependencies), do: make_ref()
    @impl true
    def expose(identity, dependencies, _params),
      do: %{identity: identity, dependencies: dependencies}
  end

  defmodule App do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :source, module: Value, params: 1),
        controller!(name: :other, module: Value, params: 2),
        controller!(name: :off, module: Value, params: false),
        controller!(
          name: :derived,
          module: Value,
          dependencies: [:source],
          params: fn %{dependencies: %{source: source}} -> source && source.value end
        ),
        controller!(name: :observer, module: Projection, dependencies: [:source]),
        controller!(name: :catalog, module: Value, params: []),
        controller!(
          name: :items,
          module: Value,
          variant: :collection,
          dependencies: [:catalog],
          collect: fn %{dependencies: %{catalog: %{value: items}}} -> items end
        ),
        controller!(
          name: :item_observer,
          module: Projection,
          dependencies: [items: collection(:items)]
        )
      ]
    end
  end

  defmodule Mailbox do
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    @impl true
    def init(_opts), do: {:ok, []}
    @impl true
    def handle_info({:barrier, caller, tag}, messages) do
      send(caller, {tag, Enum.reverse(messages)})
      {:noreply, []}
    end

    def handle_info(message, messages), do: {:noreply, [message | messages]}
  end

  def app, do: start_supervised!({App, name: nil})

  def worker do
    start_supervised!(Supervisor.child_spec({Mailbox, []}, id: make_ref()))
  end

  # The marker and all preceding updates originate from the same publisher.
  def barrier(publisher, worker) do
    caller = self()
    tag = make_ref()

    :sys.replace_state(publisher, fn state ->
      send(worker, {:barrier, caller, tag})
      state
    end)

    assert_receive {^tag, messages}, 1_000
    messages
  end

  def set(app, target, value) do
    pid = Solve.TestRuntime.worker(app, target)
    Controller.dispatch(pid, :set, value)
    assert %{value: ^value} = :sys.get_state(pid).exposed_state

    Solve.TestRuntime.settle(app)
  end

  def suspended(pid, fun) do
    :sys.suspend(pid)

    try do
      fun.()
    after
      :sys.resume(pid)
    end
  end

  def eventually(fun, attempts \\ 100)
  def eventually(fun, 0), do: assert(fun.())

  def eventually(fun, attempts) do
    if not fun.() do
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end
end

defmodule Solve.UnsubscribeTest do
  use ExUnit.Case, async: false

  import Solve.UnsubscribeFixture, except: [app: 0]
  alias Solve.{Controller, Message, Update}
  alias Solve.UnsubscribeFixture.{App, Value}

  defmodule SelfCallingApp do
    use Solve
    @impl true
    def controllers do
      [
        controller!(
          name: :source,
          module: Value,
          params: fn %{app_params: caller} ->
            result =
              try do
                Solve.unsubscribe(self(), :source)
              catch
                :exit, reason -> reason
              end

            send(caller, {:self_call, result})
            1
          end
        )
      ]
    end
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  test "unsubscribe stops raw updates but not controllers or other subscribers" do
    app = app()
    source = Solve.TestRuntime.worker(app, :source)
    worker = worker()
    assert %{value: 1} = Solve.subscribe(app, :source)
    Solve.subscribe(app, :source)
    Solve.subscribe(app, :source, worker)
    assert :ok = Solve.unsubscribe(app, :source)
    assert :ok = Solve.unsubscribe(app, :source)
    assert Solve.TestRuntime.subscribers(app).source == MapSet.new([worker])
    assert :sys.get_state(source).audience == MapSet.new([worker])
    set(app, :source, 3)

    assert [%Message{payload: %Update{exposed_state: %{value: 3}}}] =
             barrier(Solve.TestRuntime.manager(app, :source), worker)

    refute_receive %Message{}, 20
    assert Solve.TestRuntime.worker(app, :source) == source
    assert :ok = Solve.unsubscribe(app, :source, worker)
    assert Solve.TestRuntime.subscribers(app) == %{}
    assert Solve.TestRuntime.state(app, :other).subscriber_monitors == %{}
  end

  test "an unowned DOWN with a missing monitor ref is ignored" do
    app = app()
    before = :sys.get_state(app)
    send(app, {:DOWN, nil, :process, self(), :normal})
    assert :sys.get_state(app) === before
  end

  test "third-party removal retains other targets and rejects stale subscriber DOWN" do
    app = app()
    worker = worker()
    Solve.subscribe(app, :source)
    Solve.subscribe(app, :source, worker)
    Solve.subscribe(app, :other, worker)
    monitor = Solve.TestRuntime.state(app, :other).subscriber_monitors[worker]
    assert :ok = Solve.unsubscribe(app, :source, worker)
    assert Solve.TestRuntime.state(app, :other).subscriber_monitors[worker] == monitor
    assert MapSet.member?(Solve.TestRuntime.subscribers(app).source, self())
    assert :ok = Solve.unsubscribe(app, :other, worker)
    refute Map.has_key?(Solve.TestRuntime.state(app, :other).subscriber_monitors, worker)
    Solve.subscribe(app, :other, worker)
    new_monitor = Solve.TestRuntime.state(app, :other).subscriber_monitors[worker]
    assert new_monitor != monitor
    send(Solve.TestRuntime.manager(app, :other), {:DOWN, monitor, :process, worker, :normal})
    assert Solve.TestRuntime.state(app, :other).subscriber_monitors[worker] == new_monitor
    set(app, :other, 4)

    assert [%Message{payload: %Update{exposed_state: %{value: 4}}}] =
             barrier(Solve.TestRuntime.manager(app, :other), worker)
  end

  test "unknown and stopped targets are no-ops and invalid subscribers raise" do
    app = app()

    for target <- [:missing, {:missing, 1}, :off, {:items, :absent}, {:source, 1}, 123] do
      Solve.subscribe(app, target)
      assert :ok = Solve.unsubscribe(app, target)
    end

    assert Solve.TestRuntime.subscribers(app) == %{}
    assert Solve.TestRuntime.state(app, :other).subscriber_monitors == %{}

    assert_raise ArgumentError, ~r/expects a pid subscriber/, fn ->
      Solve.unsubscribe(app, :source, :not_a_pid)
    end
  end

  test "app-PID interest is removable without detaching the mandatory observer" do
    app = app()
    source = Solve.TestRuntime.worker(app, :source)
    observer = Solve.TestRuntime.worker(app, :observer)
    Solve.subscribe(app, :source, app)

    suspended(source, fn ->
      assert :ok = Solve.unsubscribe(app, :source, app)
    end)

    refute Map.has_key?(Solve.TestRuntime.subscribers(app), :source)
    refute MapSet.member?(:sys.get_state(source).audience, app)
    set(app, :source, 5)

    eventually(fn ->
      :sys.get_state(observer).exposed_state.dependencies.source == %{value: 5}
    end)

    assert Solve.TestRuntime.worker(app, :observer) == observer
  end

  test "removed subscriptions do not return after params replacement, stop, or restart" do
    app = app()
    worker = worker()
    original = Solve.TestRuntime.worker(app, :derived)
    Solve.subscribe(app, :derived, worker)
    Solve.unsubscribe(app, :derived, worker)
    set(app, :source, 3)
    replacement = Solve.TestRuntime.worker(app, :derived)
    assert replacement != original
    set(app, :source, false)
    assert Solve.TestRuntime.worker(app, :derived) == nil
    set(app, :source, 4)
    current = Solve.TestRuntime.worker(app, :derived)
    refute MapSet.member?(:sys.get_state(current).audience, worker)
    assert barrier(app, worker) ++ barrier(current, worker) == []
  end

  @tag :capture_log
  test "controller crash cannot reattach a removed subscriber" do
    app = app()
    worker = worker()
    source = Solve.TestRuntime.worker(app, :source)
    Solve.subscribe(app, :source, worker)
    Solve.unsubscribe(app, :source, worker)
    Process.exit(source, :kill)
    eventually(fn -> Solve.TestRuntime.worker(app, :source) not in [nil, source] end)
    current = Solve.TestRuntime.worker(app, :source)
    refute MapSet.member?(:sys.get_state(current).audience, worker)
    assert barrier(app, worker) ++ barrier(current, worker) == []
  end

  test "source and item interests are independent and numeric IDs remain exact" do
    app = app()
    worker = worker()
    set(app, :catalog, [{1, :integer}, {1.0, :float}])
    for target <- [:items, {:items, 1}, {:items, 1.0}], do: Solve.subscribe(app, target, worker)
    Solve.unsubscribe(app, {:items, 1}, worker)
    assert Map.has_key?(Solve.TestRuntime.subscribers(app), {:items, 1.0})
    set(app, {:items, 1}, :changed)

    assert [
             %Message{
               payload: %Update{
                 controller_name: :items,
                 exposed_state: {:item, 1, %{value: :changed}}
               }
             }
           ] =
             barrier(Solve.TestRuntime.worker(app, {:items, 1}), worker)

    Solve.unsubscribe(app, :items, worker)
    set(app, {:items, 1.0}, :float_changed)

    assert [%Message{payload: %Update{controller_name: {:items, id}}}] =
             barrier(Solve.TestRuntime.worker(app, {:items, 1.0}), worker)

    assert id === 1.0
    assert barrier(app, worker) == []
    Solve.unsubscribe(app, {:items, 1.0}, worker)
    set(app, :catalog, [])
    set(app, :catalog, [{1, :reborn}, {1.0, :reborn}])
    assert barrier(app, worker) == []

    assert Solve.TestRuntime.state(app, :items).subscribers == %{}

    projection = Solve.TestRuntime.worker(app, :item_observer)

    eventually(fn ->
      :sys.get_state(projection).exposed_state.dependencies.items.ids === [1, 1.0]
    end)
  end

  test "self-subscription is rejected before registration for singleton and item targets" do
    app = app()
    set(app, :catalog, [{1, :row}])

    # The catalog fence precedes the observer's independent publication.
    # Drain that update before taking a snapshot of the entire runtime.
    eventually(fn ->
      observer = Solve.TestRuntime.worker(app, :item_observer)
      :sys.get_state(observer).exposed_state.dependencies.items.ids == [1]
    end)

    owner = self()

    for target <- [:source, {:items, 1}] do
      pid = Solve.TestRuntime.worker(app, target)
      before = Solve.TestRuntime.state(app, target)
      controller = :sys.get_state(pid)

      assert {:error, :reentrant_subscribe} = Solve.subscribe(app, target, pid)
      assert {:error, :reentrant_subscribe} = Solve.subscribe_snapshot(app, target, pid)

      Controller.dispatch(pid, :run, fn ->
        send(owner, {:self_subscribe, Solve.subscribe(app, target)})
      end)

      assert_receive {:self_subscribe, {:error, :reentrant_subscribe}}
      assert Solve.TestRuntime.state(app, target) == before
      assert :sys.get_state(pid) == controller
    end
  end

  test "reentrant calls reject before mutation but explicit app interest can be removed" do
    app = app()
    source = Solve.TestRuntime.worker(app, :source)
    worker = worker()
    Solve.subscribe(app, :source, worker)
    Solve.subscribe(app, :source, app)
    before = Solve.TestRuntime.state(app, :source)
    caller = self()

    Controller.dispatch(source, :run, fn ->
      send(caller, {:reentrant, Solve.unsubscribe(app, :source, worker)})
    end)

    assert_receive {:reentrant, {:error, :reentrant_unsubscribe}}, 1_000
    after_reject = Solve.TestRuntime.state(app, :source)

    assert Map.take(after_reject, [:subscribers, :subscriber_monitors]) ==
             Map.take(before, [:subscribers, :subscriber_monitors])

    assert MapSet.member?(after_reject.subscribers.source, worker)

    Controller.dispatch(source, :run, fn ->
      send(caller, {:observer_removed, Solve.unsubscribe(app, :source, app)})
    end)

    assert_receive {:observer_removed, :ok}, 1_000
    assert Solve.TestRuntime.subscribers(app).source == MapSet.new([worker])
    refute MapSet.member?(:sys.get_state(source).audience, app)
  end

  test "app callbacks retain normal GenServer self-call exit behavior" do
    app = app(SelfCallingApp, params: self())
    assert_receive {:self_call, {:calling_self, _}}
    assert Process.alive?(app)
  end

  @tag :capture_log
  test "a target already dead when unsubscribe is handled counts as detached" do
    app = app()
    source = Solve.TestRuntime.worker(app, :source)
    worker = worker()
    Solve.subscribe(app, :source, worker)

    task =
      suspended(app, fn ->
        task = Task.async(fn -> Solve.unsubscribe(app, :source, worker) end)

        eventually(fn ->
          {:messages, messages} = Process.info(app, :messages)
          Enum.any?(messages, &match?({:"$gen_call", _, {:unsubscribe, :source, ^worker}}, &1))
        end)

        ref = Process.monitor(source)
        Process.exit(source, :kill)
        assert_receive {:DOWN, ^ref, :process, ^source, :killed}
        task
      end)

    assert :ok = Task.await(task)
    eventually(fn -> Solve.TestRuntime.worker(app, :source) not in [nil, source] end)
    assert Solve.TestRuntime.subscribers(app) == %{}
    # The manager may already have published loss and restart while the
    # directory was suspended. Nothing after detachment may be delivered.
    manager = Solve.TestRuntime.manager(app, :source)
    barrier(manager, worker)
    set(app, :source, 42)
    assert barrier(manager, worker) == []
  end

  test "new unsubscribe calls remove newer interests and names address the replacement app" do
    name = __MODULE__.Named
    first = app(App, name: name)
    worker = worker()
    Solve.subscribe(name, :source, worker)
    Solve.unsubscribe(name, :source, worker)
    Solve.subscribe(name, :source, worker)
    Solve.unsubscribe(name, :source, worker)
    assert Solve.TestRuntime.subscribers(first) == %{}
    GenServer.stop(first)
    replacement = app(App, name: name)
    Solve.subscribe(name, :source, worker)
    assert {:noproc, _} = catch_exit(Solve.unsubscribe(first, :source, worker))
    assert MapSet.member?(Solve.TestRuntime.subscribers(replacement).source, worker)
    assert :ok = Solve.unsubscribe(name, :source, worker)
    assert Solve.TestRuntime.subscribers(replacement) == %{}
  end

  test "global and via app names support unsubscribe" do
    registry = start_supervised!({Registry, keys: :unique, name: __MODULE__.Registry})
    assert is_pid(registry)

    for name <- [
          {:global, {__MODULE__, make_ref()}},
          {:via, Registry, {__MODULE__.Registry, :app}}
        ] do
      app = app(App, name: name)
      Solve.subscribe(name, :source)
      assert :ok = Solve.unsubscribe(name, :source)
      assert Solve.TestRuntime.subscribers(app) == %{}
    end
  end

  test "subscriber DOWN removes only that PID's targets across a disconnect wave" do
    app = app()
    Solve.subscribe(app, :source)
    Solve.subscribe(app, {:items, 1.0})
    before = Solve.TestRuntime.state(app, :items)
    source = Solve.TestRuntime.state(app, :source)
    clients = for _ <- 1..50, do: spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Enum.each(clients, &Process.exit(&1, :kill)) end)

    for {pid, id} <- Enum.with_index(clients, 1) do
      for target <- [:source, :source, {:items, id}, {:items, 1.0}] do
        Solve.subscribe(app, target, pid)
      end
    end

    first = hd(clients)

    assert Solve.TestRuntime.state(app, :items).subscriber_targets[first] ==
             MapSet.new([{:items, 1}, {:items, 1.0}])

    assert Solve.TestRuntime.state(app, :source).subscriber_targets[first] == :source

    assert :ok = Solve.unsubscribe(app, {:items, 1}, first)
    assert :ok = Solve.unsubscribe(app, :source, first)
    assert Solve.TestRuntime.state(app, :items).subscriber_targets[first] === {:items, 1.0}
    refute Map.has_key?(Solve.TestRuntime.state(app, :source).subscriber_targets, first)

    Enum.each(clients, &Process.exit(&1, :kill))

    eventually(fn ->
      Solve.TestRuntime.state(app, :items).subscriber_monitors == before.subscriber_monitors
    end)

    eventually(fn ->
      Solve.TestRuntime.state(app, :source).subscriber_monitors == source.subscriber_monitors
    end)

    assert Solve.TestRuntime.state(app, :source).subscriber_targets == source.subscriber_targets
    assert Solve.TestRuntime.state(app, :items).subscriber_targets == before.subscriber_targets

    eventually(fn ->
      Solve.TestRuntime.subscribers(app) ==
        Map.put(before.subscribers, :source, MapSet.new([self()]))
    end)
  end

  test "subscription churn leaves no retained targets or monitors" do
    app = app()
    worker = worker()
    baseline = Solve.TestRuntime.state(app, :items)

    for id <- 1..50 do
      set(app, :catalog, [{id, true}])
      Solve.subscribe(app, {:items, id}, worker)
      assert :ok = Solve.unsubscribe(app, {:items, id}, worker)
    end

    set(app, :catalog, [])
    state = Solve.TestRuntime.state(app, :items)
    assert state.subscribers == baseline.subscribers
    assert state.subscriber_monitors == baseline.subscriber_monitors
    assert state.subscriber_targets == baseline.subscriber_targets
    assert state.workers == %{}
    assert Map.keys(state.targets) |> Enum.sort() == Map.keys(baseline.targets) |> Enum.sort()
    assert {:monitors, []} = Process.info(Solve.TestRuntime.manager(app, :items), :monitors)
  end

  defp app(module \\ App, opts \\ []) do
    {:ok, app} = module.start_link(opts)

    on_exit(fn ->
      try do
        GenServer.stop(app, :shutdown)
      catch
        :exit, _ -> :ok
      end
    end)

    app
  end
end

defmodule Solve.UnsubscribeBusyControllerTest do
  use ExUnit.Case, async: true
  import Solve.UnsubscribeFixture
  alias Solve.{Controller, Message, Update}

  test "removal is idempotent while the controller is suspended" do
    app = app()
    source = Solve.TestRuntime.worker(app, :source)
    worker = worker()
    Solve.subscribe(app, :source, worker)

    suspended(source, fn ->
      assert :ok = Solve.unsubscribe(app, :source, worker)
      refute Map.has_key?(Solve.TestRuntime.subscribers(app), :source)
      assert :ok = Solve.unsubscribe(app, :source, worker)
    end)

    assert :ok = Solve.unsubscribe(app, :source, worker)
    assert Solve.TestRuntime.worker(app, :source) == source
    refute MapSet.member?(:sys.get_state(source).audience, worker)
  end

  test "queued detach cannot overtake resubscribe to the same controller" do
    app = app()
    source = Solve.TestRuntime.worker(app, :source)
    worker = worker()
    Solve.subscribe(app, :source, worker)

    task =
      suspended(source, fn ->
        assert :ok = Solve.unsubscribe(app, :source, worker)
        task = Task.async(fn -> Solve.subscribe(app, :source, worker) end)
        eventually(fn -> Solve.TestRuntime.subscribers(app)[:source] == MapSet.new([worker]) end)
        assert Task.yield(task, 0) == nil
        task
      end)

    assert %{value: 1} = Task.await(task)
    barrier(source, worker)
    set(app, :source, 9)
    assert [%Message{payload: %Update{exposed_state: %{value: 9}}}] = barrier(source, worker)
  end

  test "manager detachment breaks indirect callback cycles without restarting controllers" do
    app = app()
    a = Solve.TestRuntime.worker(app, :source)
    b = Solve.TestRuntime.worker(app, :other)
    worker = worker()
    Solve.subscribe(app, :other, worker)
    caller = self()

    Controller.dispatch(a, :run, fn ->
      send(caller, {:a_waiting, self()})

      receive do
        :begin_unsubscribe ->
          send(caller, {:cycle_unsubscribe, Solve.unsubscribe(app, :other, worker)})
      end
    end)

    assert_receive {:a_waiting, ^a}

    Controller.dispatch(b, :run, fn ->
      send(caller, {:b_waiting, self()})
      GenServer.call(a, :barrier)
      send(caller, :cycle_finished)
    end)

    assert_receive {:b_waiting, ^b}
    send(a, :begin_unsubscribe)
    assert_receive {:cycle_unsubscribe, :ok}, 2_000
    assert_receive :cycle_finished, 1_000
    assert :ok = Solve.unsubscribe(app, :other, worker)
    assert Solve.TestRuntime.worker(app, :source) == a
    assert Solve.TestRuntime.worker(app, :other) == b
  end
end

defmodule Solve.UnsubscribeAppTimeoutTest do
  use ExUnit.Case, async: true
  import Solve.UnsubscribeFixture

  test "outer app timeout does not confirm logical removal or cancel the request" do
    app = app()
    worker = worker()
    source = Solve.TestRuntime.worker(app, :source)
    Solve.subscribe(app, :source, worker)

    suspended(app, fn ->
      assert {:timeout, {GenServer, :call, [^app, {:unsubscribe, :source, ^worker}, 5_000]}} =
               catch_exit(Solve.unsubscribe(app, :source, worker))

      assert MapSet.member?(Solve.TestRuntime.subscribers(app).source, worker)
    end)

    Solve.TestRuntime.worker(app, :source)
    refute Map.has_key?(Solve.TestRuntime.subscribers(app), :source)
    refute MapSet.member?(:sys.get_state(source).audience, worker)
  end
end
