defmodule Solve.Runtime do
  @moduledoc false

  alias Solve.DependencyGraph
  alias Solve.Runtime.{Lifetime, Manager, Receiver}

  def init(module, opts) do
    Process.flag(:trap_exit, true)
    graph = DependencyGraph.resolve_module!(module)

    if Keyword.has_key?(opts, :controller_start_timeout) do
      raise ArgumentError,
            "move :controller_start_timeout to :start_timeout on each controller! declaration"
    end

    threshold = Keyword.get(opts, :publisher_threshold, 4)

    unless threshold == :infinity or (is_integer(threshold) and threshold > 0),
      do: raise(ArgumentError, "publisher_threshold must be a positive integer or :infinity")

    boot(graph, %{
      app_params: Keyword.get(opts, :params, %{}),
      publisher_threshold: threshold
    })
  end

  defp boot(graph, options) do
    order = graph.sorted_controller_names
    token = make_ref()

    owners =
      Map.new(order, fn name ->
        {:ok, pid} = Receiver.start_link(self(), token)
        {name, pid}
      end)

    managers = Enum.map(order, &Map.fetch!(owners, &1))
    {guard, _} = lifetime = Lifetime.start_link(managers, token)

    # No worker may publish before every static receiver has its wiring.
    for name <- order do
      partition = Manager.partition(graph, name, owners, options)
      :ok = GenServer.call(owners[name], {:install, token, Map.put(partition, :lifetime, guard)})
    end

    state = %{
      owners: owners,
      managers: managers,
      lifetime: lifetime,
      app_params: options.app_params
    }

    Enum.each(managers, &send(&1, {:boot, token}))

    case await(managers, token) do
      :ok ->
        {:ok, state}

      {:error, reason} ->
        terminate(reason, state)
        {:stop, reason}
    end
  end

  defp await([], _), do: :ok

  defp await([pid | rest], token) do
    receive do
      {:ready, ^token, ^pid} -> await(rest, token)
      {:EXIT, _, reason} -> {:error, reason}
    end
  end

  def handle_call(msg, from, %{owners: owners} = state) do
    case msg do
      {op, key, _} when op in [:subscribe, :unsubscribe, :snapshot] ->
        forward(owners, key, msg, from, if(op == :unsubscribe, do: :ok))

      {op, key} when op in [:controller_variant, :controller_events] ->
        forward(owners, key, msg, from, nil)

      _ ->
        GenServer.reply(from, {:error, :unsupported_call})
    end

    {:noreply, state}
  end

  # Preserve the caller identity (including remote call aliases). Never
  # wait on an owner from the directory mailbox.
  defp forward(owners, key, msg, from, missing) do
    if owner = owner(owners, key),
      do: send(owner, {:"$gen_call", from, msg}),
      else: GenServer.reply(from, missing)
  end

  defp owner(owners, {name, _}), do: owners[name]
  defp owner(owners, name), do: owners[name]

  def handle_cast({:dispatch, key, _, _} = msg, state) do
    if pid = owner(state.owners, key), do: GenServer.cast(pid, msg)
    {:noreply, state}
  end

  def handle_cast(_, state), do: {:noreply, state}

  def handle_info({:EXIT, pid, reason}, %{lifetime: {pid, _}} = state), do: {:stop, reason, state}

  def handle_info({:EXIT, pid, reason}, %{managers: managers} = state) do
    if pid in managers, do: {:stop, reason, state}, else: {:noreply, state}
  end

  def handle_info(_, %{owners: _} = state), do: {:noreply, state}

  def terminate(_, s), do: Lifetime.stop(s.lifetime, s.managers)
end
