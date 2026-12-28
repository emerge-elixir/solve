defmodule Solve.Runtime.Items do
  @moduledoc false

  alias Solve.Runtime.{Restarts, Stream, Turn, Worker}
  alias Solve.Update

  # targets routes new work; workers tracks every linked PID, including old
  # generations draining their own mailboxes. Neither waits for publication.
  def turn(s, {stops, starts, kept}, previous) do
    s =
      if starts == [] and stops == [] and previous.ids === s.ids do
        s
      else
        change(s, stops, starts, s.ids)
      end

    Turn.forward_items(s, kept, previous)
    %{s | edits: %{}}
  end

  defp change(s, stops, starts, ids) do
    {removed, s} = Enum.map_reduce(stops, s, &retire(&2, &1))
    {added, s} = Enum.map_reduce(starts, s, &launch(&2, &1))
    Stream.schedule(s, ids, removed, added)
  end

  defp launch(s, key) do
    row = Map.fetch!(s.desired, key)
    gen = s.generation + 1
    opts = Worker.options(s, key, row, gen)

    worker = %{
      key: key,
      event_ref: row.event_ref,
      gen: gen,
      revision: nil,
      retirement: nil,
      attempt: 1,
      timer: nil,
      opts: opts
    }

    {pid, s} = start(s, worker)
    target = %{pid: pid, params: row.params}
    {{key, gen}, put_in(%{s | generation: gen}.targets[key], target)}
  end

  defp start(s, worker) do
    {:ok, pid} = Worker.start_link(s, worker.opts, {Stream.publisher(s), worker.event_ref})

    timer = Process.send_after(self(), {:timeout, pid, :start}, s.spec.start_timeout)
    {pid, put_in(s.workers[pid], %{worker | timer: timer})}
  end

  defp retire(s, key) do
    {target, targets} = Map.pop!(s.targets, key)
    pid = target.pid
    worker = s.workers[pid]
    gen = s.generation + 1
    worker = retiring(%{worker | retirement: Worker.retire(pid)}, pid, s.spec.stop_timeout)
    s = %{s | generation: gen, targets: targets, workers: Map.put(s.workers, pid, worker)}
    {{key, worker.gen, gen}, s}
  end

  # The retirement deadline must not shorten a still-running initializer's
  # startup budget. The stop is already in its mailbox in either case.
  defp retiring(%{revision: nil} = w, _, _), do: w
  defp retiring(%{retirement: nil} = w, _, _), do: w

  defp retiring(w, pid, timeout),
    do: %{w | timer: Process.send_after(self(), {:timeout, pid, :stop}, timeout)}

  def initial(s, %Update{pid: pid, controller_name: key, version: {gen, 0}} = u) do
    case s.workers[pid] do
      %{key: ^key, gen: ^gen, revision: nil, timer: timer} = w when is_reference(timer) ->
        Process.cancel_timer(timer)
        worker = retiring(%{w | revision: 0, opts: nil, timer: nil}, pid, s.spec.stop_timeout)
        s = put_in(s.workers[pid], worker)
        Stream.open(s, gen, u)

      _ ->
        s
    end
  end

  def timeout(s, pid, kind) do
    case s.workers[pid] do
      %{timer: timer, revision: rev} = w
      when is_reference(timer) and
             ((kind == :start and is_nil(rev)) or (kind == :stop and is_integer(rev))) ->
        Process.exit(pid, :kill)
        put_in(s.workers[pid], %{w | timer: :expired})

      _ ->
        s
    end
  end

  def published(s, %Update{pid: pid, controller_name: {_, id} = key, version: {gen, rev}} = u) do
    case s.workers[pid] do
      %{key: ^key, gen: ^gen, revision: old} when is_integer(old) and rev > old ->
        Stream.item(put_in(s.workers[pid].revision, rev), id, u)

      _ ->
        s
    end
  end

  def exited(s, pid, reason) do
    {w, workers} = Map.pop!(s.workers, pid)
    if is_reference(w.timer), do: Process.cancel_timer(w.timer)
    s = %{s | workers: workers}
    reason = if w.timer == :expired, do: :timeout, else: reason

    if w.retirement && reason == {:shutdown, w.retirement} && w.revision != nil do
      {:ok, Stream.close(s, w.gen, :normal)}
    else
      with {:ok, s} <- Restarts.record_failure(w.key, reason, s, w.attempt) do
        {:ok, recover(s, w)}
      end
    end
  end

  # A failed first exposure never resolves membership. The original seed
  # belongs to that opening, not to today's possibly different generation.
  defp recover(s, %{revision: nil} = w) do
    {pid, s} = start(s, %{w | attempt: w.attempt + 1})

    if w.retirement do
      Worker.retire(pid, w.retirement)
      s
    else
      s = put_in(s.targets[w.key].pid, pid)
      Turn.catch_up(s, w.key, w.opts)
      s
    end
  end

  defp recover(s, %{retirement: ref} = w) when is_reference(ref),
    do: Stream.close(s, w.gen, :failed)

  defp recover(s, %{key: {_, id} = key} = w) do
    gen = s.generation + 1
    s = %{s | targets: Map.delete(s.targets, key), generation: gen}
    s = Stream.close(s, w.gen, :failed)
    ids = Enum.reject(s.ids, &(&1 === id))
    s = Stream.schedule(s, ids, [{key, w.gen, gen}], [])
    change(s, [], [key], s.ids)
  end
end
