defmodule Solve.ManagerTest do
  use ExUnit.Case, async: true

  alias Solve.{Controller, Lookup, Message}

  defmodule Input do
    use Solve.Controller, events: [:change, :pause]
    @impl true
    def init({test, :wait}, _) do
      send(test, {:opening, self()})

      receive do
        :release -> %{test: test, value: :wait}
      end
    end

    def init({test, value}, _), do: %{test: test, value: value}
    def change(n, s), do: %{s | value: n}

    def pause(_, s) do
      send(s.test, {:paused, self()})

      receive do
        :release -> s
      end
    end
  end

  defmodule Middle do
    use Solve.Controller
    @impl true
    def init({test, id}, %{a: _, b: %{value: id}}) do
      send(test, {:middle, self(), id})
      %{id: id}
    end

    @impl true
    def expose(s, _, _) do
      receive do
        :expose -> s
        :fail -> exit(:failed_exposure)
      end
    end
  end

  defmodule Sink do
    use Solve.Controller
    @impl true
    def init(id, deps) do
      send(deps.b.test, {:sink, self(), id, deps.c})
      %{id: id}
    end
  end

  defmodule Diamond do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :d, module: Sink, dependencies: [:b, :c], params: &__MODULE__.decide/1),
        controller!(
          name: :c,
          module: Middle,
          dependencies: [:a, :b],
          params: &__MODULE__.middle/1
        ),
        controller!(name: :b, module: Input, params: &{&1.app_params, 0}),
        controller!(name: :a, module: Input, params: &{&1.app_params, 0})
      ]
    end

    def middle(%{dependencies: %{b: b}}), do: if(b.value > 0, do: {b.test, b.value})

    def decide(%{dependencies: %{b: b, c: c}}) do
      send(b.test, {:decision, b.value, c})
      if b.value > 0, do: b.value
    end
  end

  defp start(module), do: start_supervised!({module, name: nil, params: self()})

  defp change(app, n), do: Solve.dispatch(app, :b, :change, n)

  test "a blocked replacement on C does not hold back the B lifecycle at D" do
    app = start(Diamond)
    %{owners: owners} = :sys.get_state(app)
    assert length(Enum.uniq(Map.values(owners))) == 4
    assert_receive {:decision, 0, nil}
    assert nil == Solve.subscribe(app, :d)
    assert nil == Solve.TestRuntime.worker(app, :c)
    for i <- [1, 2, 3, 0], do: change(app, i)

    for id <- 1..3 do
      assert_receive {:middle, c, ^id}, 1000

      if id == 1 do
        # C was initially off, so nil is a resolved value. Its new worker
        # cannot expose until we have observed the entire direct history.
        for n <- 1..3 do
          assert_receive {:decision, ^n, nil}, 1000
          assert_receive {:sink, pid, ^n, nil}, 1000
          assert_receive %Message{payload: %{controller_name: :d, pid: ^pid}}, 1000
        end

        assert_receive {:decision, 0, nil}, 1000
        assert_receive %Message{payload: %{controller_name: :d, pid: nil}}, 1000
      end

      send(c, :expose)
      assert_receive {:decision, 0, %{id: ^id}}, 1000
    end

    assert_receive {:decision, 0, nil}, 1000
    assert :sys.get_state(app).owners == owners
    refute_received {:decision, _, _}
  end

  defmodule ColdDiamond do
    use Solve
    @impl true
    def controllers do
      for spec <- Diamond.controllers() do
        if spec.name == :b, do: %{spec | params: &{&1.app_params, 1}}, else: spec
      end
    end
  end

  defp cold_start do
    test = self()

    Task.async(fn ->
      Process.flag(:trap_exit, true)

      case ColdDiamond.start_link(name: nil, params: test) do
        {:ok, app} -> GenServer.stop(app)
        error -> error
      end
    end)
  end

  @tag capture_log: true
  test "an unsuccessful first exposure cannot resolve initial startup" do
    start = cold_start()
    assert_receive {:middle, failed, 1}, 1000
    send(failed, :fail)
    assert_receive {:middle, retry, 1}, 1000
    refute failed == retry
    refute_received {:decision, _, _}
    refute_received {:sink, _, _, _}
    send(retry, :expose)
    assert_receive {:decision, 1, %{id: 1}}, 1000
    assert_receive {:sink, _, 1, %{id: 1}}
    assert :ok = Task.await(start)
  end

  defmodule Life do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :b, module: Input, params: &{&1.app_params, 1}),
        controller!(
          name: :panel,
          module: Input,
          dependencies: [:b],
          params: fn c ->
            if c.dependencies.b.value, do: {c.app_params, c.dependencies.b.value}
          end
        )
      ]
    end
  end

  test "a sender crash during planned replacement still reports loss" do
    app = start_supervised!({Life, name: nil, params: self(), publisher_threshold: 1})
    assert %{value: 1} = Solve.subscribe(app, :panel)
    manager = Solve.TestRuntime.manager(app, :panel)
    sender = :sys.get_state(manager).sender
    :sys.suspend(sender)
    change(app, 2)
    assert eventually(fn -> match?({:draining, _, true}, :sys.get_state(manager).phase) end)
    Process.exit(sender, :kill)
    assert_receive %Message{payload: loss}, 1000
    assert %{controller_name: :panel, pid: nil, exposed_state: nil} = loss
    assert_receive %Message{payload: %{controller_name: :panel, exposed_state: %{value: 2}}}, 1000
  end

  test "registration before retirement drains; later interests join the next opening" do
    app = start(Life)
    manager = Solve.TestRuntime.manager(app, :panel)
    old = Solve.TestRuntime.worker(app, :panel)
    subscriber = self()
    Controller.dispatch(old, :pause, nil)
    assert_receive {:paused, ^old}
    Controller.dispatch(old, :change, 7)
    task = Task.async(fn -> Solve.subscribe_snapshot(app, :panel, subscriber) end)

    assert eventually(fn ->
             :sys.get_state(manager).subscribers[:panel] == MapSet.new([subscriber])
           end)

    Solve.dispatch(app, :panel, :change, 8)
    change(app, :wait)
    assert eventually(fn -> match?({:stopping, ^old, _, _}, :sys.get_state(manager).phase) end)
    {:stopping, ^old, _, timer} = :sys.get_state(manager).phase
    assert :erlang.read_timer(timer) in 1_001..5_000
    assert {:error, :reentrant_subscribe} = Solve.subscribe(app, :panel, old)

    reader = join_during_transition(app)
    send(old, :release)
    assert %{pid: ^old, exposed_state: %{value: 7}} = Task.await(task)
    assert_receive %Message{payload: %{pid: ^old, exposed_state: %{value: 8}}}
    assert_receive {:opening, next}
    assert {:error, :reentrant_subscribe} = Solve.subscribe(app, :panel, next)
    assert %{pid: nil, exposed_state: nil, version: gap} = Solve.subscribe_snapshot(app, :panel)
    send(next, :release)

    assert_receive %Message{
      payload: %{pid: ^next, version: version, exposed_state: %{value: :wait}}
    }

    assert version > gap
    assert Task.await(reader) == :wait
    assert :ok == GenServer.call(manager, :await_inputs)
    refute_received %Message{}
  end

  defp join_during_transition(app) do
    subscriber = self()

    task =
      Task.async(fn ->
        assert nil == Lookup.solve(app, :panel)
        send(subscriber, :joined)
        assert_receive %Message{} = msg, 1000
        assert Lookup.handle_message(msg) != %{}
        Lookup.solve(app, :panel).value
      end)

    assert_receive :joined, 1000
    task
  end

  test "a manager orders cached and app events around replacement, startup and off inputs" do
    app = start(Life)
    o = :sys.get_state(app).owners
    old = Solve.TestRuntime.worker(app, :panel)
    initial = Lookup.solve(app, :panel)
    action = Lookup.event(initial, :change)
    Lookup.dispatch(Lookup.event(initial, :pause, self()))
    assert_receive {:paused, ^old}
    Lookup.dispatch(action, 10)
    :sys.get_state(o.panel)
    change(app, :wait)
    assert eventually(fn -> match?({:stopping, ^old, _, _}, :sys.get_state(o.panel).phase) end)
    Lookup.dispatch(action, 20)
    send(old, :release)
    assert_receive {:opening, next}
    Solve.dispatch(app, :panel, :change, 30)
    :sys.get_state(app)
    :sys.get_state(o.panel)
    Lookup.dispatch(Lookup.event(initial, :change, false), nil)
    change(app, nil)
    :sys.get_state(app)
    assert :ok == GenServer.call(o.b, :await_inputs)
    assert eventually(fn -> queued(o.panel, :b) == [nil] end)
    # This event follows the closing input, even though startup is blocked.
    Lookup.dispatch(action, 99)
    send(next, :release)
    assert :ok == GenServer.call(o.panel, :await_inputs)

    for {pid, value} <- [
          {old, 10},
          {next, :wait},
          {next, 20},
          {next, 30},
          {next, {false, nil}},
          {nil, nil}
        ] do
      assert_receive %Message{
        payload: %{controller_name: :panel, pid: actual, exposed_state: result}
      }

      assert {actual, result && result.value} == {pid, value}
    end

    refute_received %Message{payload: %{controller_name: :panel}}
    assert nil == Solve.TestRuntime.worker(app, :panel)
    Lookup.dispatch(action, 100)
    assert :ok == GenServer.call(o.panel, :await_inputs)
    change(app, 4)
    assert_receive %Message{payload: %{controller_name: :panel, exposed_state: %{value: 4}}}
    Lookup.dispatch(action, 101)
    assert_receive %Message{payload: %{controller_name: :panel, exposed_state: %{value: 101}}}
    refute_received %Message{payload: %{controller_name: :panel}}
  end

  @tag capture_log: true
  test "cached events follow crash recovery while an explicit PID stays instance-bound" do
    app = start(Life)
    owner = :sys.get_state(app).owners.panel
    old = Solve.TestRuntime.worker(app, :panel)
    action = Lookup.event(Lookup.solve(app, :panel), :change)
    Process.exit(old, :kill)
    assert_receive %Message{payload: %{controller_name: :panel, pid: nil}}
    Lookup.dispatch(action, 55)

    assert_receive %Message{
      payload: %{controller_name: :panel, pid: next, exposed_state: %{value: 1}}
    }

    assert next != old

    assert_receive %Message{
      payload: %{controller_name: :panel, pid: ^next, exposed_state: %{value: 55}}
    }

    assert :ok == GenServer.call(owner, :await_inputs)
    assert [_] = :sys.get_state(owner).restart_history.panel
  end

  defp queued(pid, key) do
    {:messages, messages} = Process.info(pid, :messages)
    for {:wire, _, _, ^key, %{exposed_state: %{value: n}}} <- messages, do: n
  end

  defp eventually(check, left \\ 500)
  defp eventually(_, 0), do: false

  defp eventually(check, left) do
    if check.() do
      true
    else
      Process.sleep(1)
      eventually(check, left - 1)
    end
  end
end
