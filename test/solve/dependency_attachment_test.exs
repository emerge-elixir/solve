defmodule Solve.DependencyAttachmentTest do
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
        # The coordinator is starting us and cannot yet accept this revision.
        # Only the delayed handshake can supply it without another event.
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
    %{first: first, last: last, sink: sink} = :sys.get_state(app).targets

    try do
      Controller.dispatch(last.pid, :set, 1)
      Controller.dispatch(last.pid, :set, 2)
      :sys.get_state(last.pid)
      assert :sys.get_state(sink.pid).state.seen == [0, 1, 2]
      assert sink.bindings.last.pid == last.pid
    after
      :sys.resume(first.pid)
    end
  end

  test "sources that resume after retry exhaustion install their latest snapshot exactly once" do
    app = start_supervised!({App, name: nil, params: :both})
    %{first: first, last: last, sink: sink} = :sys.get_state(app).targets

    try do
      assert Enum.any?(1..600, fn _ ->
               Process.sleep(10)
               match?(%{attempt: 3, timer: nil}, :sys.get_state(app).targets.sink.binding_retry)
             end)

      # Neither an obsolete dependent nor a different subscription ref may
      # complete this target's pending binding.
      retry = :sys.get_state(app).targets.sink.binding_retry
      value = :sys.get_state(app).targets.last.snapshot
      send(app, {:dependency_attached, :sink, self(), :last, retry.sources.last.ref, value})
      send(app, {:dependency_attached, :sink, sink.pid, :last, make_ref(), value})
      assert :sys.get_state(app).targets.sink.binding_retry == retry

      for source <- [first, last] do
        {:messages, messages} = Process.info(source.pid, :messages)

        requests =
          for {:"$gen_call", _, {:subscribe_dependency, request, _}} <- messages, do: request

        assert length(requests) == 4
        assert length(Enum.uniq(requests)) == 1
      end
    after
      :sys.resume(first.pid)
      :sys.resume(last.pid)
    end

    # Wait for the sources to process all queued requests, then for the app
    # and dependent to process any acknowledgements and snapshot deliveries.
    for source <- [first, last] do
      assert map_size(:sys.get_state(source.pid).subscribers) == 2
    end

    current = :sys.get_state(app).targets.sink
    assert :sys.get_state(sink.pid).state.seen == [0, 7]
    assert current.binding_retry == nil
    assert current.bindings.first.pid == first.pid
    assert current.bindings.last.pid == last.pid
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
    %{first: first, last: last, sink: sink} = :sys.get_state(app).targets

    try do
      assert map_size(sink.binding_retry.sources) == 198
      assert sink.bindings.last.pid == last.pid
      Controller.dispatch(last.pid, :set, 9)
      :sys.get_state(last.pid)
      assert :sys.get_state(sink.pid).state.seen == [0, 9]
    after
      :sys.resume(first.pid)
    end
  end
end
