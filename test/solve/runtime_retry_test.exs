defmodule Solve.RuntimeStartTimeoutTest do
  use ExUnit.Case, async: true

  defmodule SlowStart do
    use Solve.Controller

    @impl true
    def init({owner, attempts}, _dependencies) do
      [supervisor | _] = Process.get(:"$ancestors")
      send(owner, {:attempt, self(), supervisor})

      case :atomics.add_get(attempts, 1, 1) do
        n when n < 4 -> exit(:failed)
        4 -> Process.sleep(:infinity)
        _ -> %{}
      end
    end
  end

  defmodule SlowApp do
    use Solve

    @impl true
    def controllers do
      [controller!(name: :slow, module: SlowStart, params: & &1.app_params)]
    end
  end

  @tag :capture_log
  test "a start cannot outlive its attempt budget by timing out past the restart window" do
    Process.flag(:trap_exit, true)
    attempts = :atomics.new(1, [])

    # The fourth attempt times out after the first three failures have expired.
    assert {:error, {:controller_restart_limit_exceeded, :slow, :timeout}} =
             SlowApp.start_link(name: nil, params: {self(), attempts})

    assert :atomics.get(attempts, 1) == 4

    for _ <- 1..4 do
      assert_received {:attempt, child, supervisor}
      refute Process.alive?(child)
      refute Process.alive?(supervisor)
    end
  end
end

defmodule Solve.RuntimeRetryTest do
  use ExUnit.Case, async: true

  alias Solve.Controller

  defmodule Value do
    use Solve.Controller, events: [:set]

    @impl true
    def init(_, _), do: %{value: 0}
    def set(value), do: %{value: value}

    def handle_info({:inputs, owner}, state, deps) do
      send(owner, {:inputs, self(), deps})
      state
    end
  end

  defmodule Sink do
    use Solve.Controller

    @impl true
    def init(owner, _), do: %{block?: is_pid(owner)}

    defoverridable handle_call: 3

    @impl true
    def handle_call(
          {:subscribe_snapshot, subscriber} = message,
          from,
          %{params: owner, solve_app: app, state: %{block?: true}} = state
        )
        when subscriber != app do
      send(owner, {:waiting_for_observer, self()})

      receive do
        :release -> super(message, from, put_in(state.state.block?, false))
      end
    end

    def handle_call(message, from, state), do: super(message, from, state)
  end

  defmodule AttachmentApp do
    use Solve

    @impl true
    def controllers do
      [
        controller!(name: :source, module: Value),
        controller!(name: :gate, module: Value),
        controller!(
          name: :sink,
          module: Sink,
          dependencies: [:gate, :source],
          params: fn ctx -> if ctx.dependencies.gate.value > 0, do: ctx.app_params end
        )
      ]
    end
  end

  defmodule FanoutApp do
    use Solve

    @impl true
    def controllers do
      [
        controller!(name: :gate, module: Value),
        controller!(name: :source, module: Value),
        controller!(
          name: :rows,
          module: Value,
          variant: :collection,
          dependencies: [:gate, :source],
          collect: fn ctx -> for id <- 1..ctx.dependencies.gate.value//1, do: {id, true} end
        )
      ]
    end
  end

  test "one stalled source cannot monopolize reconciliation or a wave of retries" do
    app = start_supervised!({FanoutApp, name: nil})
    source = Solve.controller_pid(app, :source)
    gate = Solve.controller_pid(app, :gate)
    :sys.suspend(source)

    try do
      Controller.dispatch(gate, :set, 10)
      :sys.get_state(gate)
      assert ^gate = GenServer.call(app, {:controller_pid, :gate}, 2_000)
      assert length(:sys.get_state(app).sources.rows.exposed_state.ids) == 10

      # Wait for the first retry to block while the remaining timers fire.
      assert Enum.any?(1..100, fn _ ->
               Process.sleep(5)
               {:message_queue_len, n} = Process.info(source, :message_queue_len)
               n >= 2
             end)

      assert ^gate = GenServer.call(app, {:controller_pid, :gate}, 2_000)
    after
      :sys.resume(source)
    end

    assert Enum.any?(1..200, fn _ ->
             Process.sleep(5)
             state = :sys.get_state(app)

             Enum.all?(1..10, fn id ->
               row = state.targets[{:rows, id}]
               row.binding_retry == nil and row.bindings.source.pid == source
             end)
           end)

    assert map_size(:sys.get_state(source).subscribers) == 11
    Controller.dispatch(source, :set, 7)
    :sys.statistics(source, :get)

    for id <- 1..10 do
      row = Solve.controller_pid(app, {:rows, id})
      send(row, {:inputs, self()})
      assert_receive {:inputs, ^row, %{source: %{value: 7}, gate: %{value: 10}}}
    end

    # Retiring the same ten subscriptions also shares one wait budget.
    :sys.suspend(source)

    try do
      Controller.dispatch(gate, :set, 0)
      :sys.get_state(gate)
      assert nil == GenServer.call(app, {:controller_pid, {:rows, 1}}, 2_000)
    after
      :sys.resume(source)
    end

    assert map_size(:sys.get_state(source).subscribers) == 1
  end

  test "waiting observers share a reattachment budget and queued retries respect cancellation" do
    app = start_supervised!({AttachmentApp, name: nil, params: self()})
    gate = Solve.controller_pid(app, :gate)

    workers =
      for _ <- 1..3 do
        worker = Task.async(fn -> Process.sleep(:infinity) end)
        assert Solve.subscribe(app, :sink, worker.pid) == nil
        worker
      end

    Controller.dispatch(gate, :set, 1)
    assert_receive {:waiting_for_observer, sink}, 1_000

    try do
      assert ^gate = GenServer.call(app, {:controller_pid, :gate}, 2_000)
      assert map_size(:sys.get_state(app).pending_attachments) == 3
    after
      send(sink, :release)
    end

    [canceled | retained] = workers
    assert :ok = Solve.unsubscribe(app, :sink, canceled.pid)

    assert Enum.any?(1..200, fn _ ->
             Process.sleep(5)
             :sys.get_state(app).pending_attachments == %{}
           end)

    refs = :sys.get_state(sink).external_subscription_refs_by_pid
    refute Map.has_key?(refs, canceled.pid)
    for worker <- retained, do: assert(Map.has_key?(refs, worker.pid))
    for worker <- workers, do: Task.shutdown(worker, :brutal_kill)
  end

  test "a queued dependency call and its retry install only one physical stream" do
    app = start_supervised!({AttachmentApp, name: nil})
    source = Solve.controller_pid(app, :source)
    gate = Solve.controller_pid(app, :gate)
    :sys.suspend(source)

    try do
      Controller.dispatch(gate, :set, 1)

      assert Enum.any?(1..300, fn _ ->
               Process.sleep(10)
               {:messages, messages} = Process.info(source, :messages)

               Enum.count(messages, fn message ->
                 match?({:"$gen_call", _, {:subscribe_dependency, _, :source}}, message)
               end) >= 2
             end)
    after
      :sys.resume(source)
    end

    %{pid: sink, bindings: bindings, binding_retry: nil} = :sys.get_state(app).targets.sink
    refs = for {ref, %{subscriber: ^sink}} <- :sys.get_state(source).subscribers, do: ref
    assert refs == [bindings.source.ref]

    :sys.statistics(sink, true)
    Controller.dispatch(source, :set, 7)
    :sys.get_state(source)
    assert :sys.get_state(sink).dependencies.source.value == 7
    {:ok, stats} = :sys.statistics(sink, :get)
    assert stats[:messages_in] == 1

    Controller.dispatch(gate, :set, 0)
    :sys.get_state(gate)
    assert Solve.controller_pid(app, :sink) == nil
    refute Map.has_key?(:sys.get_state(source).subscribers, bindings.source.ref)
  end

  test "replays return a fresh snapshot without merging aliases or low-level subscriptions" do
    source = start_supervised!({Value, params: true, generation: 1})
    ref = make_ref()
    request = {self(), ref}
    assert {:ok, %{version: {1, 0}}, ^ref} = Controller.subscribe_dependency(source, request, :a)
    Controller.dispatch(source, :set, 42)

    for _ <- 1..3 do
      assert {:ok, %{version: {1, 1}, exposed_state: %{value: 42}}, ^ref} =
               Controller.subscribe_dependency(source, request, :a)
    end

    assert :failed = Controller.subscribe_dependency(source, request, :b)
    other = make_ref()
    assert {:ok, _, ^other} = Controller.subscribe_dependency(source, {self(), other}, :b)
    {:ok, _, first} = Controller.subscribe_dependency(source, self(), :a)
    {:ok, _, second} = Controller.subscribe_dependency(source, self(), :a)
    assert MapSet.size(MapSet.new([ref, other, first, second])) == 4
    assert map_size(:sys.get_state(source).subscribers) == 4
  end
end
