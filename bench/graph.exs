# mix run bench/graph.exs. One process per source/sink; no timing assertions.
defmodule GraphBench.Source do
  use Solve.Controller, events: [:set]
  @impl true
  def init(_, _), do: %{tick: 0}
  def set({seq, start}), do: %{tick: seq, start: start}
end

defmodule GraphBench.Sink do
  use Solve.Controller
  @impl true
  def init(params, _), do: params
  @impl true
  def expose(_, %{input: %{tick: 0}}, _), do: %{tick: 0}

  def expose({owner, branch, sink, change?}, %{input: input}, _) do
    # Measure at the sink, not after the observer drains a wide fan-out.
    send(owner, {branch, sink, input.tick, System.monotonic_time(:microsecond) - input.start})
    %{tick: if(change?, do: input.tick, else: 0)}
  end
end

defmodule GraphBench.App do
  use Solve
  @impl true
  def controllers do
    {owner, producers, width, dynamic, change?} = :persistent_term.get(__MODULE__)

    Enum.flat_map(1..producers, fn branch ->
      name = :"source_#{branch}"

      sinks =
        for sink <- 1..width do
          params = {owner, branch, sink, change?}

          controller!(
            name: :"sink_#{branch}_#{sink}",
            module: GraphBench.Sink,
            params: if(sink <= dynamic, do: fn _ -> params end, else: params),
            dependencies: [input: name]
          )
        end

      [controller!(name: name, module: GraphBench.Source) | sinks]
    end)
  end
end

defmodule GraphBench do
  alias GraphBench.App
  @batch 16
  def run do
    for width <- [1, 16, 256], dynamic <- Enum.uniq([0, div(width, 2), width]) do
      run_case(1, width, dynamic, false, :direct)
    end

    for producers <- [1, 4, 16], mode <- [:direct, :app], change? <- [false, true] do
      run_case(producers, 8, 0, change?, mode)
    end
  end

  defp run_case(n, width, dynamic, change?, mode) do
    Task.async(fn -> measure(n, width, dynamic, change?, mode) end) |> Task.await(60_000)
  end

  defp measure(n, width, dynamic, change?, mode) do
    :persistent_term.put(App, {self(), n, width, dynamic, change?})
    {startup, {:ok, app}} = :timer.tc(App, :start_link, [[name: nil]])

    try do
      state = :sys.get_state(app)

      sources =
        for i <- 1..n do
          name = :"source_#{i}"
          {name, state.targets[name].pid}
        end

      workers = for {_, rec} <- state.targets, do: rec.pid
      for i <- 1..3, do: batch(app, sources, workers, width, mode, i)
      samples = for i <- 4..14, do: batch(app, sources, workers, width, mode, i)
      if n > 1, do: gated_probe(app, sources, width, mode)

      per_branch =
        samples |> Enum.flat_map(& &1.latencies) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      percentiles =
        Map.new(per_branch, fn {branch, times} -> {branch, {p(times, 0.5), p(times, 0.95)}} end)

      IO.inspect(
        %{
          case: {n, width, dynamic, change?, mode},
          startup_us: startup,
          revision_plan_words: :erts_debug.size(Map.get(state, :revision_dependents, %{})),
          per_branch_us: percentiles,
          events_per_second: div(n * @batch * 1_000_000, p(Enum.map(samples, & &1.elapsed), 0.5)),
          observed_app_queue_peak: Enum.max_by(samples, & &1.queue).queue,
          drain_us: p(Enum.map(samples, & &1.drain), 0.5),
          app_red_per_event: p(Enum.map(samples, & &1.app_red), 0.5),
          worker_red_per_event: p(Enum.map(samples, & &1.worker_red), 0.5)
        },
        width: 160
      )
    after
      GenServer.stop(app)
      :persistent_term.erase(App)
    end
  end

  # Outside the timed samples: stall one source, require every other callback
  # before releasing it, then check the stalled stream drains in order too.
  defp gated_probe(app, [{_, gated} | others] = sources, width, mode) do
    first = 15 * @batch
    :sys.suspend(gated)

    try do
      produce(app, sources, mode, first)
      collect(length(others), width, first)
      ^gated = Solve.controller_pid(app, :source_1)
      @batch = info(gated, :message_queue_len)
    after
      :sys.resume(gated)
    end

    collect(1, width, first)
  end

  defp batch(app, sources, workers, width, mode, index) do
    events = length(sources) * @batch
    before_app = info(app, :reductions)
    before_workers = reductions(workers)
    first = index * @batch
    start = now()

    produce(app, sources, mode, first)
    queue = info(app, :message_queue_len)
    times = collect(length(sources), width, first)
    done = now()
    # Fence return traffic after the last callback; exclude barriers from latency.
    Enum.each(workers, &:sys.statistics(&1, :get))
    Solve.controller_pid(app, :source_1)
    drain = now() - done
    0 = info(self(), :message_queue_len)

    %{
      latencies: times,
      elapsed: done - start,
      drain: drain,
      queue: queue,
      app_red: div(info(app, :reductions) - before_app, events),
      worker_red: div(reductions(workers) - before_workers, events)
    }
  end

  defp produce(app, sources, mode, first) do
    tasks =
      for {name, pid} <- sources do
        Task.async(fn ->
          for seq <- first..(first + @batch - 1) do
            case mode do
              :direct -> Solve.Controller.dispatch(pid, :set, {seq, now()})
              :app -> Solve.dispatch(app, name, :set, {seq, now()})
            end
          end
        end)
      end

    Enum.each(tasks, &Task.await/1)
  end

  defp collect(n, width, first) do
    events = n * @batch

    {seen, times} =
      Enum.reduce(1..(events * width), {%{}, []}, fn _, {seen, times} ->
        receive do
          {branch, sink, seq, elapsed} ->
            key = {branch, sink}
            ^seq = Map.get(seen, key, first)
            {Map.put(seen, key, seq + 1), [{branch, elapsed} | times]}
        after
          5_000 -> raise "missing callback"
        end
      end)

    true =
      map_size(seen) == n * width and
        Enum.all?(seen, fn {_, next} -> next == first + @batch end)

    times
  end

  defp p(values, fraction), do: Enum.at(Enum.sort(values), ceil(length(values) * fraction) - 1)
  defp reductions(pids), do: Enum.sum_by(pids, &info(&1, :reductions))
  defp info(pid, key), do: elem(Process.info(pid, key), 1)
  defp now, do: System.monotonic_time(:microsecond)
end

GraphBench.run()
