defmodule Solve.TestDistribution do
  @moduledoc false

  def start do
    unless Node.alive?() do
      {_, 0} = System.cmd("epmd", ["-daemon"])
      {:ok, _} = Node.start(:"solve_lookup_#{System.pid()}", :shortnames)

      ExUnit.Callbacks.on_exit(fn ->
        :ok = Node.stop()
        await_stopped(System.monotonic_time(:millisecond) + 2_000)
      end)
    end
  end

  # Node.stop/0 can return with :net_kernel gone but Node.alive?/0 still
  # true. Don't let the next test mistake a retiring node for a live one.
  defp await_stopped(deadline) do
    if Node.alive?() do
      if System.monotonic_time(:millisecond) >= deadline do
        raise "local distribution did not stop on #{node()}"
      end

      Process.sleep(1)
      await_stopped(deadline)
    end
  end
end
