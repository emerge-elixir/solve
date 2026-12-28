defmodule Solve.Runtime.Restarts do
  @moduledoc false

  @restart_limit 3
  @restart_window 5_000

  def prune(state) do
    schedule_pruning(%{
      state
      | restart_history: recent_history(state.restart_history),
        restart_timer: nil
    })
  end

  def record_failure(target, reason, state, attempt \\ 1) do
    now = System.monotonic_time(:millisecond)
    previous = Map.get(state.restart_history, target, [])
    timestamps = [now | recent_timestamps(previous, now)]
    state = schedule_pruning(put_in(state.restart_history[target], timestamps))

    # A slow start can span the whole rolling window without ever succeeding.
    if attempt > @restart_limit or length(timestamps) > @restart_limit,
      do: {:stop, {:controller_restart_limit_exceeded, target, reason}, state},
      else: {:ok, state}
  end

  defp recent_timestamps(timestamps, now),
    do: Enum.filter(timestamps, &(now - &1 < @restart_window))

  defp recent_history(history) do
    now = System.monotonic_time(:millisecond)

    Enum.reduce(history, %{}, fn {target, timestamps}, acc ->
      case recent_timestamps(timestamps, now) do
        [] -> acc
        recent -> Map.put(acc, target, recent)
      end
    end)
  end

  defp schedule_pruning(%{restart_timer: nil, restart_history: history} = state)
       when map_size(history) > 0 do
    now = System.monotonic_time(:millisecond)

    expires_at =
      Enum.reduce(history, now + @restart_window, fn {_target, timestamps}, earliest ->
        min(earliest, List.last(timestamps) + @restart_window)
      end)

    delay = max(expires_at - now, 1)
    %{state | restart_timer: Process.send_after(self(), :prune_restart_history, delay)}
  end

  defp schedule_pruning(state), do: state
end
