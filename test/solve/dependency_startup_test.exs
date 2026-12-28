defmodule Solve.DependencyStartupTest do
  use ExUnit.Case, async: true

  alias Solve.Controller

  defmodule Source do
    use Solve.Controller, events: [:set]
    @impl true
    def init(_, _), do: %{pid: self(), value: 0}
    def set(value, state), do: %{state | value: value}
  end

  defmodule Sink do
    use Solve.Controller

    @impl true
    def init(mode, %{first: first, last: last}) do
      :ok = :sys.suspend(first.pid)

      if mode == :both do
        # Publish while this consumer is still initializing.
        Controller.dispatch(last.pid, :set, 7)
        %{revision: 1} = :sys.get_state(last.pid)
        :ok = :sys.suspend(last.pid)
      end

      %{seen: []}
    end

    @impl true
    def deps_changed(state, %{last: last}, _), do: %{seen: state.seen ++ [last.value]}
  end

  defmodule App do
    use Solve

    @impl true
    def controllers do
      [
        controller!(name: :first, module: Source),
        controller!(name: :last, module: Source),
        controller!(
          name: :sink,
          module: Sink,
          params: & &1.app_params,
          dependencies: [:first, :last]
        )
      ]
    end
  end

  test "a blocked first source does not cost a healthy source intermediate values" do
    app = start_supervised!({App, name: nil, params: :first})
    %{first: first, last: last, sink: sink} = Solve.TestRuntime.targets(app)

    try do
      Controller.dispatch(last.pid, :set, 1)
      Controller.dispatch(last.pid, :set, 2)
      :sys.get_state(last.pid)
      :sys.get_state(Solve.TestRuntime.manager(app, :last))
      :ok = GenServer.call(Solve.TestRuntime.manager(app, :sink), :await_inputs)
      assert :sys.get_state(sink.pid).state.seen == [0, 1, 2]
    after
      :sys.resume(first.pid)
    end
  end

  test "a value delivered during startup survives even if both publishers stall" do
    app = start_supervised!({App, name: nil, params: :both})
    %{first: first, last: last, sink: sink} = Solve.TestRuntime.targets(app)

    try do
      :sys.get_state(Solve.TestRuntime.manager(app, :last))
      :ok = GenServer.call(Solve.TestRuntime.manager(app, :sink), :await_inputs)
      assert :sys.get_state(sink.pid).state.seen == [0, 7]
    after
      :sys.resume(first.pid)
      :sys.resume(last.pid)
    end
  end

  defmodule WideApp do
    use Solve

    @impl true
    def controllers do
      aliases = for i <- 1..197, do: {:"alias_#{i}", :first}

      [
        controller!(name: :first, module: Source),
        controller!(name: :last, module: Source),
        controller!(name: :sink, module: Sink, dependencies: [:first] ++ aliases ++ [:last])
      ]
    end
  end

  test "a long prefix of stalled aliases cannot starve the final healthy binding" do
    app = start_supervised!({WideApp, name: nil})
    %{first: first, last: last, sink: sink} = Solve.TestRuntime.targets(app)

    try do
      Controller.dispatch(last.pid, :set, 9)
      :sys.get_state(last.pid)
      :sys.get_state(Solve.TestRuntime.manager(app, :last))
      :ok = GenServer.call(Solve.TestRuntime.manager(app, :sink), :await_inputs)
      assert :sys.get_state(sink.pid).state.seen == [0, 9]
    after
      :sys.resume(first.pid)
    end
  end
end
