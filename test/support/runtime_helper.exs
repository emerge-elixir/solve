defmodule Solve.TestRuntime do
  @moduledoc false

  def manager(app, {name, _}), do: manager(app, name)
  def manager(app, name), do: Map.fetch!(:sys.get_state(app).owners, name)
  def state(app, name), do: :sys.get_state(manager(app, name))

  # Tests and benchmarks sometimes need to gate or kill a particular worker.
  # This is a point-in-time observation, not a stable event destination.
  def worker(app, target) do
    if record = state(app, target).targets[target], do: record.pid
  end

  def subscribers(app) do
    for pid <- :sys.get_state(app).managers,
        {key, pids} <- :sys.get_state(pid).subscribers,
        into: %{},
        do: {key, pids}
  end

  def targets(app) do
    for pid <- :sys.get_state(app).managers,
        {key, target} <- :sys.get_state(pid).targets,
        into: %{},
        do: {key, target}
  end

  # Only after producers have stopped. The directory call fences app casts;
  # each manager then fences its workers and their outgoing publications
  # before the next dependent is visited. Not a general quiescence check.
  def settle(app) do
    for manager <- :sys.get_state(app).managers do
      :ok = GenServer.call(manager, :await_inputs)
    end

    :ok
  end
end
