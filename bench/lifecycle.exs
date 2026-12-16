# MIX_ENV=prod ERL_FLAGS='+S 4:4' mix run bench/lifecycle.exs
# This measures process memory and source/coordinator work, not throughput.
defmodule LifecycleBench.Source do
  use Solve.Controller, events: [:set]
  @impl true
  def init(value, _), do: %{value: value}
  def set(value), do: %{value: value}
end

defmodule LifecycleBench.Reader do
  use Solve.Controller
  @impl true
  def init(value, _), do: %{value: value}

  def handle_info({:sample, owner}, state, %{catalog: input}) do
    send(owner, {:input, input.value})
    state
  end
end

defmodule LifecycleBench.App do
  use Solve
  alias LifecycleBench.{Reader, Source}

  @impl true
  def controllers do
    mode = :persistent_term.get(__MODULE__)
    child = if mode == :live, do: Reader, else: Source

    [
      controller!(name: :catalog, module: Source, params: & &1.app_params),
      controller!(
        name: mode,
        module: child,
        variant: :collection,
        dependencies: [:catalog],
        collect: &collect/1
      )
    ]
  end

  defp collect(%{dependencies: %{catalog: %{value: value}}}) when is_list(value), do: value

  defp collect(%{dependencies: %{catalog: %{value: n}}}) do
    ids = if n > 0, do: 1..n, else: abs(n)..1//-1
    for id <- ids, do: {id, true}
  end
end

defmodule LifecycleBench do
  alias LifecycleBench.App
  alias Solve.Controller

  def run do
    IO.inspect(:code.get_mode(), label: "code loading mode")

    try do
      for size <- [128, 512, 1_024], shape <- [:scalar, :list], mode <- [:live, :ignored] do
        Task.async(fn -> sample(size, shape, mode) end) |> Task.await(60_000) |> IO.inspect()
      end
    after
      :persistent_term.erase(App)
    end
  end

  defp sample(size, shape, mode) do
    :persistent_term.put(App, mode)
    entries = for i <- 1..size, do: {i, true}

    {initial, update} =
      if shape == :list, do: {entries, Enum.reverse(entries)}, else: {size, -size}

    {:ok, app} = App.start_link(name: nil, params: initial)

    try do
      src = Solve.controller_pid(app, :catalog)
      rows = for {id, _} <- entries, do: Solve.controller_pid(app, {mode, id})
      source_before = info(src, :reductions)
      app_before = info(app, :reductions)
      Controller.dispatch(src, :set, update)
      :sys.statistics(src, :get)
      ^src = Solve.controller_pid(app, :catalog)
      source_work = info(src, :reductions) - source_before
      app_work = info(app, :reductions) - app_before

      for row <- rows do
        :sys.statistics(row, :get)
        0 = info(row, :message_queue_len)
      end

      # Heap size classes can move in either direction after a forced GC.
      memory = for _ <- 1..2, do: child_memory(rows)
      ids = Enum.to_list(size..1//-1)
      ^ids = Solve.subscribe(app, mode).ids
      for {pid, id} <- Enum.with_index(rows, 1), do: ^pid = Solve.controller_pid(app, {mode, id})

      sample = hd(rows)

      if mode == :live do
        send(sample, {:sample, self()})

        receive do
          {:input, ^update} -> :ok
        after
          1_000 -> raise "stale input"
        end
      end

      deps = :sys.get_state(sample).dependencies
      words = if Map.has_key?(deps, :catalog), do: :erts_debug.flat_size(deps.catalog), else: 0
      monitors = map_size(:sys.get_state(src).subscriber_monitor_refs_by_pid)
      true = monitors == size + 1

      %{
        rows: size,
        mode: mode,
        shape: shape,
        child_mib_after_gc: memory,
        catalog_words_per_child: words,
        child_reductions_per_event: if(mode == :ignored, do: event_work(app, rows)),
        source_reductions: source_work,
        app_reductions: app_work,
        source_monitors: monitors
      }
    after
      GenServer.stop(app)
    end
  end

  # Measure local dispatch separately from layout changes. Equal values
  # avoid publication. A final changing event proves each mailbox made
  # progress without the coordinator; it is outside the reduction sample.
  defp event_work(app, rows) do
    batch = 2_048
    :sys.suspend(app)

    try do
      work =
        for row <- Enum.take(rows, 16) do
          Task.async(fn ->
            before = info(row, :reductions)
            for _ <- 1..batch, do: Controller.dispatch(row, :set, true)
            :sys.statistics(row, :get)
            reductions = info(row, :reductions) - before
            Controller.dispatch(row, :set, :done)
            %{value: :done} = Controller.subscribe(row)
            reductions
          end)
        end

      div(Enum.sum(Task.await_many(work)), length(work) * batch)
    after
      :sys.resume(app)
    end
  end

  defp info(pid, field), do: elem(Process.info(pid, field), 1)

  defp child_memory(rows) do
    bytes =
      Enum.sum_by(rows, fn pid ->
        true = :erlang.garbage_collect(pid)
        info(pid, :memory)
      end)

    Float.round(bytes / 1_048_576, 2)
  end
end

LifecycleBench.run()
