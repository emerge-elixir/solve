defmodule Solve.CollectionFilterTest do
  use ExUnit.Case, async: false

  alias Solve.CollectionFilterTest.Filter

  defmodule Row do
    use Solve.Controller, events: [:set]
    @impl true
    def init(n, _), do: %{n: n}
    def set(n), do: %{n: n}
  end

  defmodule Sink do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{}
    @impl true
    def expose(_, deps, _), do: %{ids: deps.filtered.ids}
  end

  defmodule App do
    use Solve
    @impl true
    def controllers do
      filter = collection(:items, Function.capture(Filter, :allow, 2))

      [
        controller!(name: :tick, module: Row, params: 0),
        controller!(
          name: :items,
          variant: :collection,
          module: Row,
          collect: fn _ -> [a: 1, b: 2] end
        ),
        controller!(name: :fixed, module: Sink, dependencies: [filtered: filter]),
        controller!(
          name: :dynamic,
          module: Sink,
          dependencies: [:tick, filtered: filter],
          params: fn ctx ->
            send(ctx.app_params, {:params, ctx.dependencies.filtered.ids})
            true
          end
        )
      ]
    end
  end

  test "an external filter code change invalidates both lifecycle and edit bases" do
    load(0)

    on_exit(fn ->
      :code.purge(Filter)
      :code.delete(Filter)
      :code.purge(Filter)
    end)

    app = start_supervised!({App, name: nil, params: self()})
    assert_receive {:params, [:a, :b]}
    assert %{ids: [:a, :b]} = Solve.subscribe(app, :fixed)

    for {limit, n, ids} <- [{1, 3, [:b]}, {0, 4, [:a, :b]}] do
      load(limit)
      # Only :dynamic re-evaluates the filter before the next row edit.
      Solve.dispatch(app, :tick, :set, n)
      assert_receive {:params, ^ids}
      Solve.dispatch(app, {:items, :b}, :set, n)
      assert_receive {:params, ^ids}
      Solve.TestRuntime.settle(app)
      assert %{ids: ^ids} = Solve.subscribe(app, :fixed)
      assert %{ids: ^ids} = Solve.subscribe(app, :dynamic)
    end
  end

  defp load(limit) do
    Code.with_diagnostics(fn ->
      Code.compile_string("""
      defmodule #{inspect(Filter)} do
        def allow(_, %{n: n}), do: n > #{limit}
      end
      """)
    end)
  end
end
