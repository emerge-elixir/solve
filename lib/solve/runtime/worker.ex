defmodule Solve.Runtime.Worker do
  @moduledoc false
  use GenServer
  alias Solve.Controller
  alias Solve.Runtime.{Lifetime, Sender, Stream}

  def options(s, key, row, gen) do
    [
      solve_app: s.app,
      controller_name: key,
      generation: gen,
      timeout: s.spec.start_timeout,
      params: row.params,
      callbacks: row.callbacks,
      dependencies: s.deps,
      dependency_versions: s.versions
    ]
  end

  # The manager supervises its own temporary worker. Acknowledging the OTP
  # start before user initialization keeps the manager's mailbox available.
  def start_link(s, opts, publication \\ {nil, nil}) do
    GenServer.start_link(
      __MODULE__,
      {self(), s.spec.module, opts, s.lifetime, s.token, publication}
    )
  end

  # Only the tagged exit proves the worker drained up to this mailbox marker.
  # User callbacks can exit with :normal before the marker is processed.
  def retire(pid, ref \\ make_ref()) do
    GenServer.cast(pid, {:retire, ref})
    ref
  end

  @impl true
  def init(args), do: {:ok, :starting, {:continue, args}}

  @impl true
  def handle_continue({owner, module, opts, guard, token, {stream, event_ref}}, :starting) do
    # The manager has already resumed. Register before any callback can
    # trap exits or block; shutdown cannot miss a late user initializer.
    :ok = Lifetime.register(guard, token)

    case module.init(opts) do
      {:ok, state} ->
        state =
          Map.merge(state, %{
            manager: owner,
            graph_token: token,
            row_stream: stream,
            membership_ref: event_ref
          })

        open(state)

      {:stop, reason} ->
        {:stop, reason, :starting}
    end
  end

  defp open(%{row_stream: nil} = s) do
    # Still in handle_continue: even messages sent by init itself must come
    # after revision zero. The manager never waits on the worker's mailbox.
    {routes, audience} =
      GenServer.call(s.manager, {:initialized, s.graph_token, s.generation}, :infinity)

    s = Map.merge(s, %{routes: routes, audience: audience})
    Stream.publish(s)
    send(s.manager, {:opened, s.graph_token, self()})
    {:noreply, s}
  end

  defp open(s) do
    send(s.manager, {:initial, self(), Stream.worker_snapshot(s)})
    {:noreply, s}
  end

  @impl true
  def handle_call(msg, from, s), do: s.module.handle_call(msg, from, s)

  @impl true
  def handle_cast({:delegate, token, sender}, %{graph_token: token, audience: %MapSet{}} = s)
      when is_pid(sender),
      do: {:noreply, %{s | audience: sender}}

  def handle_cast(
        {:register, token, op, pid, from},
        %{graph_token: token, audience: audience} = s
      ) do
    s = %{s | audience: Sender.add(audience, token, pid)}
    reply = if op == :snapshot, do: Stream.worker_snapshot(s), else: s.exposed_state
    GenServer.reply(from, reply)
    {:noreply, s}
  end

  def handle_cast({:unregister, token, pid}, %{graph_token: token, audience: audience} = s),
    do: {:noreply, %{s | audience: Sender.remove(audience, token, pid)}}

  def handle_cast(
        {:input, token, app, key, version, value},
        %{graph_token: token, solve_app: app, dependencies: deps} = s
      )
      when is_map_key(deps, key),
      do: Controller.__handle_dependency_replace__(key, version, value, s)

  def handle_cast(
        {:input, token, app, [_, _ | _] = keys, version, value},
        %{graph_token: token, solve_app: app, dependencies: deps} = s
      ) do
    # Check the whole list before running any user callback. Each alias still
    # has its own version fence, hook and exposure in this mailbox turn.
    if declared?(keys, deps) do
      Enum.reduce(keys, {:noreply, s}, fn key, {:noreply, acc} ->
        Controller.__handle_dependency_replace__(key, version, value, acc)
      end)
    else
      {:noreply, s}
    end
  end

  def handle_cast({:input, _, _, _, _, _}, s), do: {:noreply, s}

  def handle_cast({:inputs, token, changes}, %{graph_token: token} = s),
    do: apply_changes(s, changes)

  def handle_cast({:inputs, token, callbacks, changes}, %{graph_token: token} = s),
    do: apply_changes(%{s | callbacks: callbacks}, changes)

  def handle_cast({:inputs, _, _}, s), do: {:noreply, s}
  def handle_cast({:inputs, _, _, _}, s), do: {:noreply, s}

  def handle_cast({:input_fence, ref}, %{audience: sender} = s) when is_pid(sender) do
    send(sender, {:input_fence, s.graph_token, ref})
    {:noreply, s}
  end

  def handle_cast({:input_fence, ref}, s) do
    send(s.manager, {:input_fence, self(), ref})
    {:noreply, s}
  end

  def handle_cast({:retire, ref}, s), do: {:stop, {:shutdown, ref}, s}
  def handle_cast(msg, s), do: s.module.handle_cast(msg, s)

  @impl true
  def handle_info(msg, s), do: s.module.handle_info(msg, s)

  defp declared?([], _), do: true
  defp declared?([key | rest], deps) when is_map_key(deps, key), do: declared?(rest, deps)
  defp declared?(_, _), do: false

  defp apply_changes(s, changes) do
    next =
      Enum.reduce(changes, s, fn change, acc ->
        change = expand(change, acc)
        {:noreply, next} = Controller.__handle_dependency_update_message__(change, acc)
        next
      end)

    {:noreply, next}
  end

  defp expand({:patch, change, ids, puts}, s) do
    value = Solve.Collection.patch(Map.fetch!(s.dependencies, change.key), ids, puts)
    %{change | value: value}
  end

  defp expand(change, _), do: change
end
