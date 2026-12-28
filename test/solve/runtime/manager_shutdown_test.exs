defmodule Solve.ManagerShutdownTest do
  use ExUnit.Case, async: true

  alias Solve.TestRuntime

  defmodule Source do
    use Solve.Controller, events: [:change]
    @impl true
    def init(_, _), do: %{mode: :initial}
    def change(mode), do: %{mode: mode}
  end

  defmodule Child do
    use Solve.Controller, events: [:hold]
    @impl true
    def init({:opening, test}, _), do: hold(test)
    def init(_, _), do: %{}

    def hold(test) do
      Process.flag(:trap_exit, true)
      send(test, {:held, self()})

      receive do
        :release -> %{}
      end
    end
  end

  defmodule App do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :source, module: Source),
        controller!(name: :panel, module: Child, dependencies: [:source], params: &panel/1),
        controller!(
          name: :rows,
          module: Child,
          variant: :collection,
          dependencies: [:source],
          collect: &rows/1
        )
      ]
    end

    defp panel(%{dependencies: %{source: %{mode: :exit}}}), do: exit(:normal)
    defp panel(%{dependencies: %{source: %{mode: :raise}}}), do: raise("params failed")

    defp panel(%{dependencies: %{source: %{mode: :stall}}, app_params: test}) do
      Child.hold(test)
      true
    end

    defp panel(_), do: true

    defp rows(%{dependencies: %{source: %{mode: :replace}}, app_params: test}),
      do: [{1, {:opening, test}}]

    defp rows(%{dependencies: %{source: %{mode: :stall}}, app_params: test}) do
      Child.hold(test)
      []
    end

    defp rows(_), do: [{1, true}]
  end

  setup context do
    opts = [name: nil, params: self(), publisher_threshold: 1]

    app =
      if context[:supervised] do
        start_supervised!({App, opts}, id: :graph, restart: :temporary)
      else
        {:ok, app} = GenServer.start(App, opts)
        on_exit(fn -> if Process.alive?(app), do: GenServer.stop(app) end)
        app
      end

    assert %{} = Solve.subscribe(app, :panel)
    panel = TestRuntime.worker(app, :panel)
    sender = TestRuntime.state(app, :panel).sender
    assert is_pid(sender)
    {guard, table} = :sys.get_state(app).lifetime
    %{app: app, panel: panel, sender: sender, guard: guard, table: table}
  end

  defp watch(pids) do
    on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)
    for pid <- pids, do: {pid, Process.monitor(pid)}
  end

  defp assert_stopped(monitors) do
    for {pid, ref} <- monitors do
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1000
    end
  end

  test "a failed sender ends the affected lifetime without restarting its peers", ctx do
    row = TestRuntime.worker(ctx.app, {:rows, 1})
    Process.exit(ctx.sender, :kill)
    assert_receive %Solve.Message{payload: loss}, 1000
    assert %{controller_name: :panel, pid: nil} = loss
    assert_receive %Solve.Message{payload: %{controller_name: :panel, pid: next}}, 1000
    assert is_pid(next) and next != ctx.panel
    refute Process.alive?(ctx.panel)
    assert TestRuntime.worker(ctx.app, {:rows, 1}) == row
  end

  test "exit(:normal) in params cannot orphan the worker or its sender", ctx do
    monitors = watch([ctx.panel, ctx.sender])
    ref = Process.monitor(ctx.app)
    Solve.dispatch(ctx.app, :source, :change, :exit)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1000
    assert_stopped(monitors)
  end

  @tag capture_log: true
  test "a params exception stops a blocked worker and keeps the original exception", ctx do
    monitors = watch([ctx.panel, ctx.sender])
    ref = Process.monitor(ctx.app)
    Solve.dispatch(ctx.app, :panel, :hold, self())
    assert_receive {:held, _}
    Solve.dispatch(ctx.app, :source, :change, :raise)

    assert_receive {:DOWN, ^ref, :process, _, {%RuntimeError{message: "params failed"}, stack}},
                   1000

    assert [{App, :panel, _, _} | _] = stack
    assert_stopped(monitors)
  end

  @tag :supervised
  test "the supervisor stops the app without escalating to kill", ctx do
    monitors = stall(ctx)
    ref = Process.monitor(ctx.app)
    assert :ok = stop_supervised(:graph)
    assert_receive {:DOWN, ^ref, :process, _, :shutdown}
    assert_stopped(monitors)
  end

  for action <- [:stop, :kill, :manager_failure, :guard_failure] do
    @tag capture_log: true
    test "#{action} needs no cooperation from params, collect or trapped workers", ctx do
      monitors = stall(ctx)
      stop(unquote(action), ctx)
      assert_stopped(monitors)
      assert :ets.info(ctx.table) == :undefined
    end
  end

  defp stall(%{app: app, panel: panel, sender: sender, guard: guard}) do
    %{owners: %{panel: pm, rows: rm}, managers: managers} = :sys.get_state(app)
    source = TestRuntime.worker(app, :source)
    Solve.dispatch(app, :panel, :hold, self())
    assert_receive {:held, ^panel}
    Solve.dispatch(app, {:rows, 1}, :hold, self())
    assert_receive {:held, old}
    Solve.dispatch(app, :source, :change, :replace)
    assert_receive {:held, next}
    monitors = watch([app, guard, source, panel, sender, old, next | managers])
    Solve.dispatch(app, :source, :change, :stall)
    assert_receive {:held, ^pm}
    assert_receive {:held, ^rm}
    monitors
  end

  defp stop(:stop, ctx), do: GenServer.stop(ctx.app, :normal, 1000)
  defp stop(:kill, ctx), do: Process.exit(ctx.app, :kill)
  defp stop(:guard_failure, ctx), do: Process.exit(ctx.guard, :kill)
  defp stop(:manager_failure, ctx), do: Process.exit(TestRuntime.manager(ctx.app, :source), :kill)

  test "the manager can route a new item, but user code waits for lifetime registration", ctx do
    %{app: app, guard: guard} = ctx
    old = TestRuntime.worker(app, {:rows, 1})
    :sys.suspend(guard)

    try do
      Solve.dispatch(app, :source, :change, :replace)
      assert :ok = GenServer.call(TestRuntime.manager(app, :source), :await_inputs)
      next = TestRuntime.worker(app, {:rows, 1})
      assert is_pid(next) and next != old
      ref = Process.monitor(next)
      GenServer.stop(app, :normal, 1000)
      assert_receive {:DOWN, ^ref, :process, ^next, _}, 1000
      refute_received {:held, ^next}
    after
      if Process.alive?(guard), do: :sys.resume(guard)
    end
  end

  test "shutdown does not announce worker crashes to subscribers", ctx do
    assert %{mode: :initial} = Solve.subscribe(ctx.app, :source)
    assert %{ids: [1]} = Solve.subscribe(ctx.app, :rows)
    assert %{} = Solve.subscribe(ctx.app, {:rows, 1})
    monitors = watch([ctx.guard, ctx.panel, ctx.sender | :sys.get_state(ctx.app).managers])
    GenServer.stop(ctx.app)
    assert_stopped(monitors)
    refute_received %Solve.Message{}
  end
end
