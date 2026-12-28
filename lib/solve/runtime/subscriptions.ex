defmodule Solve.Runtime.Subscriptions do
  @moduledoc false

  alias Solve.Runtime.{Sender, Stream}
  alias Solve.{SubscriberIndex, Update}

  def handle_call({operation, target, subscriber}, {caller, _tag} = from, state)
      when operation in [:subscribe, :snapshot] and is_pid(subscriber) do
    cond do
      not valid_target?(target, state) ->
        {:reply, nil, state}

      own_target?(target, caller, state) or own_target?(target, subscriber, state) ->
        {:reply, {:error, :reentrant_subscribe}, state}

      true ->
        state = register_subscriber(target, subscriber, state)
        acquire(state, target, subscriber, operation, from)
    end
  end

  def handle_call({:unsubscribe, target, subscriber}, {caller, _}, state)
      when is_pid(subscriber) do
    if own_target?(target, caller, state) and subscriber != state.app do
      {:reply, {:error, :reentrant_unsubscribe}, state}
    else
      {:reply, :ok, unregister_subscriber(target, subscriber, state)}
    end
  end

  def handle_call({:controller_events, _}, _, s), do: {:reply, s.events, s}

  def handle_call({:controller_variant, name}, _, %{name: name} = s),
    do: {:reply, s.spec.variant, s}

  def handle_call({:controller_variant, _}, _, s), do: {:reply, nil, s}
  def handle_call(_, _, s), do: {:reply, {:error, :unsupported_call}, s}

  defp valid_target?(name, %{name: name}), do: true
  defp valid_target?({name, _}, %{name: name, spec: %{variant: :collection}}), do: true
  defp valid_target?(_, _), do: false

  defp own_target?(key, pid, %{stream: _} = s), do: target_pid(key, s) == pid
  defp own_target?(_, pid, s), do: is_map_key(s.workers, pid)

  defp acquire(%{stream: _} = s, target, _, op, _) do
    Stream.audience(s, target)
    u = Stream.snapshot(s, target)
    {:reply, if(op == :snapshot, do: u, else: u.exposed_state), s}
  end

  defp acquire(s, _, subscriber, op, from) do
    if pid = target_pid(s.name, s) do
      GenServer.cast(pid, {:register, s.token, op, subscriber, from})
      {:noreply, Sender.promote(s)}
    else
      {:reply, if(op == :snapshot, do: Stream.absent(s)), s}
    end
  end

  defp target_pid(target, state) do
    case Map.get(state.targets, target) do
      nil -> nil
      record -> record.pid
    end
  end

  def notify(target, value, state) do
    if subscribers = Map.get(state.subscribers, target) do
      message = Update.message(value)
      Enum.each(subscribers, &send(&1, message))
    end
  end

  defp register_subscriber(target, subscriber, state) do
    subscribers =
      Map.update(state.subscribers, target, MapSet.new([subscriber]), &MapSet.put(&1, subscriber))

    {monitors, targets} =
      SubscriberIndex.put(state.subscriber_monitors, state.subscriber_targets, subscriber, target)

    %{
      state
      | subscribers: subscribers,
        subscriber_targets: targets,
        subscriber_monitors: monitors
    }
  end

  defp subscribed?(target, subscriber, state) do
    MapSet.member?(Map.get(state.subscribers, target, MapSet.new()), subscriber)
  end

  defp unregister_subscriber(target, subscriber, state) do
    if subscribed?(target, subscriber, state) do
      {monitors, targets} =
        SubscriberIndex.delete(
          state.subscriber_monitors,
          state.subscriber_targets,
          subscriber,
          target
        )

      state = %{state | subscriber_monitors: monitors, subscriber_targets: targets}
      drop_registration(target, subscriber, state)
    else
      state
    end
  end

  def down(pid, ref, %{subscriber_monitors: monitors} = state) do
    if Map.get(monitors, pid) == ref, do: remove_subscriber(pid, state), else: state
  end

  defp remove_subscriber(subscriber, state) do
    {owned, monitors, targets} =
      SubscriberIndex.pop_down(state.subscriber_monitors, state.subscriber_targets, subscriber)

    state = %{state | subscriber_monitors: monitors, subscriber_targets: targets}
    Enum.reduce(owned, state, &drop_registration(&1, subscriber, &2))
  end

  defp drop_registration(target, subscriber, state) do
    remaining = MapSet.delete(state.subscribers[target], subscriber)

    subscribers =
      if MapSet.size(remaining) == 0,
        do: Map.delete(state.subscribers, target),
        else: Map.put(state.subscribers, target, remaining)

    state = %{state | subscribers: subscribers}
    remove_interest(state, target, subscriber)
    state
  end

  defp remove_interest(%{stream: _} = s, target, _), do: Stream.audience(s, target)

  defp remove_interest(s, _, subscriber) do
    if pid = target_pid(s.name, s), do: GenServer.cast(pid, {:unregister, s.token, subscriber})
  end
end
