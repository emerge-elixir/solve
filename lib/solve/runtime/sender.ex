defmodule Solve.Runtime.Sender do
  @moduledoc false
  use GenServer

  alias Solve.Runtime.Stream
  alias Solve.Update

  # Only after revision zero. The manager orders the cutover between its
  # registration casts, so this set matches the worker's at the cutover,
  # even if the worker has not yet processed the triggering registration.
  def promote(%{sender: nil, publisher_threshold: n, phase: phase} = s)
      when is_integer(n) and (phase == :idle or elem(phase, 0) == :fence) do
    audience = s.subscribers[s.name]

    if audience && MapSet.size(audience) >= n do
      worker = s.targets[s.name].pid
      args = {self(), worker, s.token, audience}
      {:ok, sender} = GenServer.start_link(__MODULE__, args)
      GenServer.cast(worker, {:delegate, s.token, sender})
      %{s | sender: sender}
    else
      s
    end
  end

  def promote(s), do: s

  # From here on only the worker sends audience edits and revisions. Never
  # demote: a new direct send could overtake the sender's pending revisions.
  def add(sender, token, pid) when is_pid(sender) do
    send(sender, {:add, token, pid})
    sender
  end

  def add(audience, _, pid), do: MapSet.put(audience, pid)

  def remove(sender, token, pid) when is_pid(sender) do
    send(sender, {:remove, token, pid})
    sender
  end

  def remove(audience, _, pid), do: MapSet.delete(audience, pid)

  @impl true
  def init({manager, worker, token, audience}) do
    {:ok,
     %{
       manager: manager,
       worker: worker,
       token: token,
       ref: Process.monitor(worker),
       audience: audience,
       closing: nil
     }}
  end

  @impl true
  def handle_info({token, %Update{pid: worker} = u}, %{token: token, worker: worker} = s) do
    Stream.push(s.audience, u)
    {:noreply, s}
  end

  def handle_info({:add, token, pid}, %{token: token} = s),
    do: {:noreply, %{s | audience: MapSet.put(s.audience, pid)}}

  def handle_info({:remove, token, pid}, %{token: token} = s),
    do: {:noreply, %{s | audience: MapSet.delete(s.audience, pid)}}

  def handle_info({:input_fence, token, ref}, %{token: token} = s) do
    send(s.manager, {:input_fence, s.worker, ref})
    {:noreply, s}
  end

  # DOWN follows all sends by this worker. Close follows the manager's
  # processing of EXIT. Either can be first; never finish on just one.
  def handle_info({:DOWN, ref, :process, _, _}, %{ref: ref} = s), do: close(s, :worker)
  def handle_info({:close, token}, %{token: token} = s), do: close(s, :manager)
  def handle_info(_, s), do: {:noreply, s}

  defp close(%{closing: other} = s, side) when other != nil and other != side,
    do: {:stop, {:shutdown, s.token}, s}

  defp close(s, side), do: {:noreply, %{s | closing: side}}
end
