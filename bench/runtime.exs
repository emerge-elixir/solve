# Run with: mix run bench/runtime.exs
# Timings are diagnostics, not CI thresholds. See bench/lookup.exs for bursts.

defmodule SolveBench.Item do
  use Solve.Controller, events: [:set]
  @impl true
  def init(_params, _dependencies), do: %{value: 0}
  def set(value), do: %{value: value}
end

defmodule SolveBench.Sum do
  use Solve.Controller
  @impl true
  def init(_params, _dependencies), do: nil
  @impl true
  def expose(_state, %{items: items} = deps, _params) do
    %{
      sum: Enum.reduce(items, 0, fn {_, item}, acc -> acc + item.value end),
      first: hd(items.ids),
      tick: get_in(deps, [:tick, :value])
    }
  end
end

defmodule SolveBench.App do
  use Solve
  @impl true
  def controllers do
    items =
      controller!(name: :items, module: SolveBench.Item, variant: :collection, collect: &rows/1)

    sums =
      [:sum1, :sum2, :sum3, :sum4]
      |> Enum.with_index(1)
      |> Enum.map(fn {name, index} ->
        controller!(
          name: name,
          module: SolveBench.Sum,
          params: fn %{app_params: %{fanout: fanout}} -> index <= fanout end,
          dependencies: [items: collection(:items)]
        )
      end)

    [items | sums]
  end

  def rows(%{app_params: %{size: size}}), do: Enum.map(1..size, &{&1, true})
end

defmodule SolveBench.Filtered do
  use Solve
  @impl true
  def controllers do
    [
      controller!(name: :tick, module: SolveBench.Item),
      controller!(
        name: :items,
        module: SolveBench.Item,
        variant: :collection,
        collect: &SolveBench.App.rows/1
      ),
      controller!(
        name: :sum1,
        module: SolveBench.Sum,
        dependencies: [:tick, items: collection(:items, &visible?/2)]
      )
    ]
  end

  defp visible?(id, row), do: rem(id, 2) == 1 and row.value >= 0
end

defmodule SolveBench.Structural do
  use Solve
  @impl true
  def controllers do
    [
      controller!(name: :layout, module: SolveBench.Item),
      controller!(
        name: :items,
        module: SolveBench.Item,
        variant: :collection,
        dependencies: [:layout],
        collect: &rows/1
      ),
      controller!(name: :sum1, module: SolveBench.Sum, dependencies: [items: collection(:items)])
    ]
  end

  defp rows(%{app_params: %{mode: mode, size: size}, dependencies: %{layout: %{value: n}}}) do
    ids =
      case mode do
        :reorder when rem(n, 2) == 1 -> size..1//-1
        :reorder -> 1..size
        :churn -> (n + 1)..(n + size)
      end

    Enum.map(ids, &{&1, true})
  end
end

defmodule SolveBench do
  alias Solve.{Controller, Lookup, Message, Update}

  def run do
    IO.puts("Collection.new/1: median of five samples (microseconds)")

    for size <- [1_000, 2_000, 4_000] do
      entries = Enum.map(1..size, &{&1, %{value: 0}})
      samples = for _ <- 1..5, do: elem(:timer.tc(fn -> Solve.Collection.new(entries) end), 0)
      IO.inspect({size, Enum.at(Enum.sort(samples), 2)}, label: "bulk build")
    end

    for size <- [1_000, 2_000, 4_000] do
      message_sizes(size, :unfiltered, SolveBench.App, 1)
      message_sizes(size, :included, SolveBench.Filtered, 1)
      message_sizes(size, :excluded, SolveBench.Filtered, 2)
    end

    IO.puts("Runtime: 5 warmups, 31 samples. Pairs are {p50, p95}.")

    for size <- [1_000, 2_000, 4_000],
        {mode, fanout} <- [
          edit: 1,
          edit: 4,
          filtered: 1,
          crossing: 1,
          unrelated: 1,
          reorder: 1,
          churn: 1
        ] do
      Task.async(fn -> measure(%{mode: mode, size: size, fanout: fanout}) end)
      |> Task.await(60_000)
      |> IO.inspect(label: "runtime")
    end
  end

  # Keep mailbox inspection out of the timed runs. Neither measure is wire traffic.
  defp message_sizes(size, scenario, module, id) do
    {:ok, app} = module.start_link(name: nil, params: %{size: size, fanout: 1})
    sink = Solve.controller_pid(app, :sum1)
    row = Solve.controller_pid(app, {:items, id})
    Solve.subscribe(app, :items)
    :sys.suspend(sink)

    try do
      Controller.dispatch(row, :set, 1)
      :sys.get_state(row)
      ^row = Solve.controller_pid(app, {:items, id})
      {:messages, [%Solve.DependencyUpdate{} = edit]} = Process.info(sink, :messages)
      raw = receive_update(app, :items)

      IO.inspect(
        %{
          rows: size,
          scenario: scenario,
          op: edit.op,
          flat_words: :erts_debug.flat_size(edit),
          external_bytes: :erlang.external_size(edit),
          raw_external_bytes: :erlang.external_size(raw)
        },
        label: "one internal edit vs raw push"
      )
    after
      :sys.resume(sink)
      Solve.unsubscribe(app, :items)
      GenServer.stop(app)
    end
  end

  defp measure(%{mode: mode, fanout: fanout} = config) do
    {module, target} =
      case mode do
        :edit -> {SolveBench.App, {:items, 1}}
        mode when mode in [:filtered, :crossing] -> {SolveBench.Filtered, {:items, 1}}
        :unrelated -> {SolveBench.Filtered, :tick}
        _ -> {SolveBench.Structural, :layout}
      end

    {startup_us, {:ok, app}} = :timer.tc(module, :start_link, [[name: nil, params: config]])

    try do
      driver = {target, Solve.controller_pid(app, target)}

      sums =
        for name <- Enum.take([:sum1, :sum2, :sum3, :sum4], fanout),
            do: Solve.subscribe_snapshot(app, name)

      Lookup.collection(app, :items)
      :sys.statistics(app, true)

      {warm_us, _} =
        :timer.tc(fn -> Enum.each(1..100, fn _ -> Lookup.collection(app, :items) end) end)

      {:ok, stats} = :sys.statistics(app, :get)
      :sys.statistics(app, false)
      0 = stats[:messages_in]

      for n <- 1..5, do: sample(app, driver, sums, config, n)
      samples = for n <- 6..36, do: sample(app, driver, sums, config, n)
      :erlang.garbage_collect()

      result = %{
        scenario: config,
        startup_us: startup_us,
        warm_100_reads_us: warm_us,
        warm_coordinator_calls: stats[:messages_in],
        owner_heap_words_after_gc: info(self(), :total_heap_size),
        owner_queue_max_observed: Enum.max_by(samples, & &1.queued).queued,
        percentiles: summarize(samples)
      }

      :ok = Lookup.unsubscribe(app, :items)
      for sum <- sums, do: :ok = Solve.unsubscribe(app, sum.controller_name)
      0 = map_size(Lookup.Recovery.bindings())
      0 = info(self(), :message_queue_len)
      result
    after
      GenServer.stop(app)
    end
  end

  # Arrival times share a dispatch origin. Hold the collection message until all
  # sums arrive, so Lookup work cannot delay observing dependent convergence.
  defp sample(app, {target, driver}, sums, config, n) do
    crossing_out? = config.mode == :crossing and rem(n, 2) == 1
    value = if crossing_out?, do: -n, else: n
    expected = expected_exposure(config, value)
    before_app = info(app, :reductions)
    before_driver = info(driver, :reductions)
    before_sums = sum_reductions(sums)
    start = now()
    Controller.dispatch(driver, :set, value)
    message = if config.mode != :unrelated, do: receive_update(app, :items)
    published = now()
    queued = info(self(), :message_queue_len)

    for %{controller_name: name, pid: pid, version: {generation, revision}} <- sums do
      version = {generation, revision + n}

      %Message{payload: %Update{pid: ^pid, version: ^version, exposed_state: ^expected}} =
        receive_update(app, name)
    end

    converged = now()
    # On a tick the sums may hear from the driver before the app does. Wait
    # for the end of its broadcast before fencing the coordinator. Reported
    # reductions include the barriers but neither arrival timer does.
    if is_nil(message), do: :sys.statistics(driver, :get)
    ^driver = Solve.controller_pid(app, target)

    metrics = %{
      queued: queued,
      convergence_us: converged - start,
      coordinator_reductions: info(app, :reductions) - before_app,
      driver_reductions: info(driver, :reductions) - before_driver,
      dependents_reductions: sum_reductions(sums) - before_sums
    }

    if message do
      before_lookup = info(self(), :reductions)

      {us, %{^app => %Lookup.Updated{collections: [:items]}}} =
        :timer.tc(Lookup, :handle_message, [message])

      reductions = info(self(), :reductions) - before_lookup
      installed = Lookup.collection(app, :items)
      true = map_size(installed.items) == config.size
      # The raw snapshot keeps the edited row even when the filter drops it.
      first = if crossing_out?, do: 1, else: expected.first
      true = hd(installed.ids) == first
      true = installed.items[first].value == if(crossing_out?, do: value, else: expected.sum)

      Map.merge(metrics, %{
        publication_us: published - start,
        lookup_us: us,
        lookup_reductions: reductions
      })
    else
      metrics
    end
  end

  defp expected_exposure(%{mode: mode, size: size}, n) do
    case mode do
      :edit -> %{first: 1, sum: n, tick: nil}
      :crossing when n < 0 -> %{first: 3, sum: 0, tick: 0}
      mode when mode in [:filtered, :crossing] -> %{first: 1, sum: n, tick: 0}
      :unrelated -> %{first: 1, sum: 0, tick: n}
      :reorder -> %{first: if(rem(n, 2) == 1, do: size, else: 1), sum: 0, tick: nil}
      :churn -> %{first: n + 1, sum: 0, tick: nil}
    end
  end

  defp receive_update(app, name) do
    receive do
      %Message{type: :update, payload: %Update{app: ^app, controller_name: ^name}} = msg -> msg
    after
      10_000 -> raise "missing update for #{inspect(name)}"
    end
  end

  defp summarize([sample | _] = samples) do
    Map.new(Map.keys(Map.delete(sample, :queued)), fn key ->
      values = Enum.sort(Enum.map(samples, &Map.fetch!(&1, key)))
      {key, {Enum.at(values, 15), Enum.at(values, 29)}}
    end)
  end

  defp sum_reductions(sums), do: Enum.sum_by(sums, &info(&1.pid, :reductions))
  defp info(pid, key), do: elem(Process.info(pid, key), 1)
  defp now, do: System.monotonic_time(:microsecond)
end

SolveBench.run()
