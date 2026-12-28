defmodule Solve.DirectPublicationTest do
  use ExUnit.Case, async: true

  alias Solve.{Controller, Lookup, Message, Update}

  defmodule Meter do
    use Solve.Controller, events: [:change]
    @impl true
    def init(_, _), do: %{n: 0}
    def change(n), do: %{n: n}
  end

  defmodule Ledger do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{sum: 0}
    @impl true
    def deps_changed(s, %{meter: meter}, test) do
      sum = s.sum + if(meter, do: meter.n, else: 0)
      send(test, {:step, meter, sum})
      %{sum: sum}
    end
  end

  defmodule App do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :meter, module: Meter),
        controller!(
          name: :ledger,
          module: Ledger,
          dependencies: [:meter],
          params: & &1.app_params
        )
      ]
    end
  end

  setup do
    app = start_supervised!({App, name: nil, params: self()})
    assert_receive {:step, %{n: 0}, 0}
    %{app: app, owners: :sys.get_state(app).owners, worker: Solve.TestRuntime.worker(app, :meter)}
  end

  defp suspended(pid, fun) do
    :sys.suspend(pid)

    try do
      fun.()
    after
      :sys.resume(pid)
    end
  end

  defp wait_for(fun, attempts \\ 500)
  defp wait_for(fun, 0), do: assert(fun.())

  defp wait_for(fun, attempts) do
    unless fun.() do
      Process.sleep(2)
      wait_for(fun, attempts - 1)
    end
  end

  defp changes(worker) do
    for n <- [10, 20, 20, 30, 0], do: Controller.dispatch(worker, :change, n)
    assert :sys.get_state(worker).revision == 4
  end

  defp steps do
    for {n, sum} <- [{10, 10}, {20, 30}, {30, 60}, {0, 60}] do
      assert_receive {:step, %{n: actual}, total}, 1000
      assert {actual, total} == {n, sum}
    end

    refute_received {:step, _, _}
  end

  test "the publishing manager receives no exposure traffic", %{app: app, owners: o, worker: w} do
    assert %{n: 0} = Lookup.solve(app, :meter)
    assert %{n: 0} = Solve.subscribe(app, :meter)

    suspended(o.meter, fn ->
      changes(w)

      for n <- [10, 20, 30, 0] do
        assert_receive %Message{payload: %Update{pid: ^w, exposed_state: %{n: value}}} = msg, 1000
        assert n == value
        assert Lookup.handle_message(msg) != %{}
        assert Lookup.solve(app, :meter).n == n
      end

      steps()
      assert {:messages, []} = Process.info(o.meter, :messages)
    end)

    Solve.TestRuntime.settle(app)
    refute_received %Message{}
    refute_received {:step, _, _}
  end

  test "only the consuming manager forwards inputs and rejects foreign or stale revisions", %{
    owners: o,
    worker: w
  } do
    suspended(o.ledger, fn ->
      Controller.dispatch(w, :change, 10)
      assert :sys.get_state(w).revision == 1
      refute_received {:step, _, _}

      assert {:messages, [{:wire, token, owner, :meter, update} = packet]} =
               Process.info(o.ledger, :messages)

      next = %{update | version: {1, 2}, exposed_state: %{n: 99}}
      send(o.ledger, packet)
      send(o.ledger, {:wire, make_ref(), owner, :meter, next})
      send(o.ledger, {:wire, token, self(), :meter, next})

      for bad <- [
            %{next | pid: self()},
            %{next | pid: nil},
            %{next | app: self()},
            %{next | version: {2, 0}}
          ] do
        send(o.ledger, {:wire, token, owner, :meter, bad})
      end
    end)

    Controller.dispatch(w, :change, 20)
    assert_receive {:step, %{n: 10}, 10}
    assert_receive {:step, %{n: 20}, 30}
    assert :ok = GenServer.call(o.ledger, :await_inputs)
    refute_received {:step, _, _}
  end

  test "the fourth reader delegates delivery; worker loss follows all handed-off updates", ctx do
    %{app: app, worker: w} = ctx
    [a, b, c] = readers = for _ <- 1..3, do: spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Enum.each(readers, &Process.exit(&1, :kill)) end)
    for pid <- [a, b, a, self()], do: Solve.subscribe(app, :meter, pid)
    assert Solve.TestRuntime.state(app, :meter).sender == nil
    assert %{n: 0} = Solve.subscribe(app, :meter, c)
    sender = Solve.TestRuntime.state(app, :meter).sender
    assert is_pid(sender)
    Solve.unsubscribe(app, :meter, c)
    Solve.TestRuntime.settle(app)
    assert Solve.TestRuntime.state(app, :meter).sender == sender

    suspended(sender, fn ->
      changes(w)
      steps()
      Process.exit(w, :kill)
      wait_for(fn -> Solve.TestRuntime.worker(app, :meter) == nil end)
      refute_received %Message{}
    end)

    for n <- [10, 20, 30, 0] do
      assert_receive %Message{payload: update}, 1000
      assert %{pid: ^w, exposed_state: %{n: ^n}} = update
    end

    assert_receive %Message{payload: %{pid: nil, exposed_state: nil}}, 1000
    assert_receive %Message{payload: %{pid: next, exposed_state: %{n: 0}}}, 1000
    refute next == w
    refute Process.alive?(sender)
  end

  test "a lost reply times out without cancelling surviving interest", %{
    app: app,
    owners: o,
    worker: w
  } do
    :sys.suspend(w)
    owner = self()
    {dead, ref} = spawn_monitor(fn -> Solve.subscribe_snapshot(app, :meter, self(), 250) end)
    task = Task.async(fn -> catch_exit(Solve.subscribe_snapshot(app, :meter, owner, 250)) end)
    wait_for(fn -> :sys.get_state(o.meter).subscribers[:meter] == MapSet.new([owner, dead]) end)
    Process.exit(w, :kill)
    assert_receive %Message{payload: %{pid: nil, exposed_state: nil}}, 1000
    assert_receive %Message{payload: %{pid: fresh, exposed_state: %{n: 0}}}, 1000
    assert {:timeout, _} = Task.await(task)
    assert_receive {:DOWN, ^ref, :process, ^dead, {:timeout, _}}, 1000
    wait_for(fn -> :sys.get_state(o.meter).subscribers[:meter] == MapSet.new([owner]) end)
    assert :ok == GenServer.call(o.meter, :await_inputs)
    assert :sys.get_state(fresh).audience == MapSet.new([owner])
    Controller.dispatch(fresh, :change, 1)
    assert_receive %Message{payload: %{pid: ^fresh, exposed_state: %{n: 1}}}, 1000
  end
end
