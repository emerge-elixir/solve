# Run with: mix run bench/lookup.exs
# Local diagnostics, not CI thresholds. Each consumer owns a fresh Lookup cache.

Code.require_file("../test/support/runtime_helper.exs", __DIR__)

defmodule LookupBench.Row do
  use Solve.Controller, events: [:set]
  @impl true
  def init(_, _), do: %{value: 0}
  def set(value), do: %{value: value}
end

defmodule LookupBench.App do
  use Solve
  @impl true
  def controllers do
    [
      controller!(
        name: :rows,
        module: LookupBench.Row,
        variant: :collection,
        collect: fn %{app_params: size} -> for id <- 1..size, do: {id, true} end
      )
    ]
  end
end

defmodule LookupBench do
  alias Solve.{Controller, Lookup, Message, Update}

  def run do
    for size <- [1_000, 2_000, 4_000] do
      with_app(size, fn app, row ->
        Task.async(fn -> sample(app, row, size) end)
        |> Task.await(30_000)
        |> IO.inspect(label: "one edited row, Lookup.handle_message/1 only")
      end)
    end

    with_app(4_000, fn app, row -> burst(app, row, 20) end)

    for size <- [256, 1_024], mode <- [:pid, :aliases] do
      with_app(size, fn app, _row ->
        Task.async(fn -> visibility(app, size, mode) end)
        |> Task.await(30_000)
        |> IO.inspect(label: "accepted item push, owner reductions")
      end)
    end
  end

  # Distinct local :via addresses resolving to the same app directory.
  def whereis_name({app, _id}), do: app

  defp visibility(app, size, mode) do
    snapshots =
      for id <- 1..size do
        address = if mode == :pid, do: app, else: {:via, __MODULE__, {app, id}}
        Lookup.solve(address, {:rows, id})
        Solve.subscribe_snapshot(app, {:rows, id}, self())
      end

    # Synthetic revisions isolate the Lookup consumer from delivery and fan-out.
    samples =
      for revision <- 1..5 do
        messages =
          for %{version: {generation, _}} = snapshot <- snapshots do
            Update.message(%{
              snapshot
              | version: {generation, revision},
                exposed_state: %{value: revision}
            })
          end

        before = info(self(), :reductions)
        Enum.each(messages, fn msg -> %{^app => _} = Lookup.handle_message(msg) end)
        div(info(self(), :reductions) - before, size)
      end

    %{rows: size, mode: mode, median_reductions: Enum.at(Enum.sort(samples), 2)}
  end

  defp with_app(size, fun) do
    {:ok, app} = LookupBench.App.start_link(name: nil, params: size)

    try do
      fun.(app, Solve.TestRuntime.worker(app, {:rows, 1}))
    after
      GenServer.stop(app)
    end
  end

  defp sample(app, row, size) do
    Lookup.collection(app, :rows)
    for value <- 1..5, do: edit(app, row, value)

    samples = for value <- 6..36, do: edit(app, row, value)
    times = samples |> Enum.map(&elem(&1, 0)) |> Enum.sort()
    reductions = samples |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    :erlang.garbage_collect()

    %{
      rows: size,
      p50_us: Enum.at(times, 15),
      p95_us: Enum.at(times, 29),
      median_reductions: Enum.at(reductions, 15),
      external_bytes: elem(hd(samples), 2),
      heap_words_after_gc: info(self(), :total_heap_size)
    }
  end

  defp edit(app, row, value) do
    Controller.dispatch(row, :set, value)
    message = next_update(app)
    {us, reductions} = install(app, message)
    {us, reductions, :erlang.external_size(message)}
  end

  defp install(app, message) do
    before = info(self(), :reductions)
    {us, %{^app => _}} = :timer.tc(Lookup, :handle_message, [message])
    {us, info(self(), :reductions) - before}
  end

  defp burst(app, row, count) do
    owner = self()
    fast = consumer(app, count, owner, false)
    slow = consumer(app, count, owner, true)

    for _ <- 1..2 do
      receive do
        :ready -> :ok
      after
        5_000 -> raise "consumer did not subscribe"
      end
    end

    manager = Solve.TestRuntime.manager(app, :rows)

    queues =
      for value <- 1..count do
        Controller.dispatch(row, :set, value)
        # Barriers for the row and its publisher, not the two consumers.
        :sys.statistics(row, :get)
        :sys.statistics(manager, :get)
        {info(fast.pid, :message_queue_len), info(slow.pid, :message_queue_len)}
      end

    send(slow.pid, :drain)
    ^row = Solve.TestRuntime.worker(app, {:rows, 1})

    {fast_lengths, slow_lengths} = Enum.unzip(queues)

    IO.inspect(
      %{
        updates: count,
        fast_peak: Enum.max(fast_lengths),
        gated_peak: Enum.max(slow_lengths),
        fast: Task.await(fast),
        gated: Task.await(slow)
      },
      label: "burst: observed queue peaks and Lookup installation"
    )
  end

  defp consumer(app, count, owner, gated?) do
    Task.async(fn ->
      Lookup.collection(app, :rows)
      send(owner, :ready)

      if gated? do
        receive do
          :drain -> :ok
        after
          10_000 -> raise "drain timed out"
        end
      end

      heap = info(self(), :total_heap_size)
      samples = for _ <- 1..count, do: install(app, next_update(app))
      ^count = Lookup.collection(app, :rows).items[1].value
      0 = info(self(), :message_queue_len)
      {times, reductions} = Enum.unzip(samples)
      times = Enum.sort(times)

      %{
        pre_drain_heap_words: heap,
        p50_us: Enum.at(times, ceil(count * 0.50) - 1),
        p95_us: Enum.at(times, ceil(count * 0.95) - 1),
        median_reductions: Enum.at(Enum.sort(reductions), ceil(count * 0.50) - 1)
      }
    end)
  end

  defp next_update(app) do
    receive do
      %Message{type: :update, payload: %Update{app: ^app, controller_name: :rows}} = msg -> msg
    after
      5_000 -> raise "missing collection update"
    end
  end

  defp info(pid, key) do
    case Process.info(pid, key) do
      {^key, value} -> value
      nil -> 0
    end
  end
end

LookupBench.run()
