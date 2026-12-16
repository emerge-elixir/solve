defmodule Solve.SubscriberIndex do
  @moduledoc false

  # Runtime keys are target atoms or {source, id}; controller keys are refs.
  # None can be a MapSet, so the common single-key case needs no wrapper.
  def put(monitors, index, pid, key) do
    monitors = Map.put_new_lazy(monitors, pid, fn -> Process.monitor(pid) end)

    index =
      Map.update(index, pid, key, fn
        ^key -> key
        %MapSet{} = keys -> MapSet.put(keys, key)
        other -> MapSet.new([other, key])
      end)

    {monitors, index}
  end

  # Called only after finding the registration in the forward index.
  def delete(monitors, index, pid, key) do
    case Map.fetch!(index, pid) do
      ^key ->
        {ref, monitors} = Map.pop!(monitors, pid)
        Process.demonitor(ref, [:flush])
        {monitors, Map.delete(index, pid)}

      %MapSet{} = keys ->
        remaining = MapSet.delete(keys, key)
        value = if MapSet.size(remaining) == 1, do: Enum.at(remaining, 0), else: remaining
        {monitors, Map.put(index, pid, value)}
    end
  end

  # The matching DOWN already consumed the monitor. Don't scan the mailbox
  # for another copy during a wave of disconnects.
  def pop_down(monitors, index, pid) do
    keys =
      case Map.fetch!(index, pid) do
        %MapSet{} = keys -> MapSet.to_list(keys)
        key -> [key]
      end

    {keys, Map.delete(monitors, pid), Map.delete(index, pid)}
  end
end
