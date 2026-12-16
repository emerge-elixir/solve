# mix run bench/bindings.exs. Compare coordinator work, not delivery latency.
defmodule BindingBench.Item do
  use Solve.Controller, events: [:set]
  @impl true
  def init(_, _), do: %{value: 0}
  def set(value), do: %{value: value}

  def handle_info({:inputs, owner}, state, deps) do
    send(owner, {:inputs, self(), deps})
    state
  end
end

defmodule BindingBench.App do
  use Solve
  alias BindingBench.Item

  @impl true
  def controllers do
    {mode, width, count, _driver} = :persistent_term.get(__MODULE__)
    size = if mode in [:shared, :distinct], do: 4_000, else: 1
    extra = for i <- 1..width//1, do: controller!(name: :"extra_#{i}", module: Item)

    sources = [
      controller!(name: :tick, module: Item),
      controller!(
        name: :rows,
        module: Item,
        variant: :collection,
        collect: fn _ -> entries(size) end
      )
      | extra
    ]

    sources ++ consumers(mode, count, Enum.map(extra, & &1.name))
  end

  defp entries(n), do: for(i <- 1..n, do: {i, true})

  defp consumers(:children, count, extra) do
    [
      controller!(
        name: :children,
        module: Item,
        variant: :collection,
        dependencies: [{:view, collection(:rows)} | extra],
        collect: fn _ -> entries(count) end
      )
    ]
  end

  defp consumers(:fixed, 1, extra) do
    [controller!(name: :sink_1, module: Item, dependencies: [{:view, collection(:rows)} | extra])]
  end

  defp consumers(mode, count, _) do
    for i <- 1..count do
      offset = if mode == :distinct, do: i, else: 1
      filter = fn id, row -> __MODULE__.keep(id, row, offset) end

      controller!(
        name: :"sink_#{i}",
        module: Item,
        params: &__MODULE__.params/1,
        dependencies: [:tick, view: collection(:rows, filter)]
      )
    end
  end

  def keep(id, row, offset), do: rem(id + offset, 2) == 0 and row.value >= 0

  def params(ctx),
    do: map_size(ctx.dependencies.view.items) == 2_000 and ctx.dependencies.tick.value >= 0
end

defmodule BindingBench do
  alias BindingBench.App

  @patterns [
    {Solve.Runtime, :sync_single_binding, 5},
    {Solve.Runtime, :sync_snapshot_binding, 5},
    {App, :keep, 3},
    {App, :params, 1}
  ]

  def run do
    IO.puts("{mode, unrelated sources, consumers, driver}; median app reductions, 31 edits")
    for width <- [0, 32, 256], do: run_case({:fixed, width, 1, :row})
    for width <- [0, 32], do: run_case({:children, width, 128, :row})
    for mode <- [:shared, :distinct], driver <- [:tick, :row], do: run_case({mode, 0, 8, driver})
    run_case({:shared, 0, 1, :tick})
  end

  defp run_case(config) do
    Task.async(fn -> measure(config) end) |> Task.await(60_000) |> IO.inspect(width: 150)
  end

  defp measure({mode, _, count, driver} = config) do
    :persistent_term.put(App, config)
    {:ok, app} = App.start_link(name: nil)

    try do
      target = if driver == :row, do: {:rows, 1}, else: :tick
      source = Solve.controller_pid(app, target)

      sinks =
        for i <- 1..count do
          name = if mode == :children, do: {:children, i}, else: :"sink_#{i}"
          Solve.controller_pid(app, name)
        end

      edit = fn n ->
        {:reductions, before} = Process.info(app, :reductions)
        Solve.Controller.dispatch(source, :set, n)
        :sys.statistics(source, :get)
        ^source = Solve.controller_pid(app, target)
        {:reductions, after_edit} = Process.info(app, :reductions)
        Enum.each(sinks, &:sys.statistics(&1, :get))
        after_edit - before
      end

      for n <- 1..5, do: edit.(n)
      samples = for n <- 6..36, do: edit.(n)
      calls = count_calls(fn -> edit.(37) end)

      for {sink, i} <- Enum.with_index(sinks, 1) do
        # A real reader keeps these bindings live in embedded releases too.
        send(sink, {:inputs, self()})

        deps =
          receive do
            {:inputs, ^sink, values} -> values
          after
            1_000 -> raise "missing dependency read"
          end

        cond do
          driver == :tick -> 37 = deps.tick.value
          mode == :distinct and rem(i, 2) == 0 -> false = Map.has_key?(deps.view.items, 1)
          true -> 37 = deps.view.items[1].value
        end
      end

      {config, Enum.at(Enum.sort(samples), 15), calls, cache_size(app)}
    after
      GenServer.stop(app)
      :persistent_term.erase(App)
    end
  end

  # Keep tracing and heap inspection outside the measured samples.
  defp count_calls(fun) do
    for pattern <- @patterns, do: 1 = :erlang.trace_pattern(pattern, true, [:local, :call_count])

    try do
      fun.()

      Map.new(@patterns, fn {_, name, _} = pattern ->
        {:call_count, calls} = :erlang.trace_info(pattern, :call_count)
        {name, calls}
      end)
    after
      for pattern <- @patterns, do: :erlang.trace_pattern(pattern, false, [:local, :call_count])
    end
  end

  defp cache_size(app) do
    # Measure inside the owner so shared rows aren't flattened by a message.
    owner = self()

    :sys.replace_state(
      app,
      fn state ->
        cache = Map.get(state, :projections, %{})
        words = :erts_debug.size({state.sources, cache}) - :erts_debug.size({state.sources, %{}})
        send(owner, {:cache, %{entries: map_size(cache), extra_words: words}})
        state
      end,
      30_000
    )

    receive do
      {:cache, sizes} -> sizes
    end
  end
end

BindingBench.run()
