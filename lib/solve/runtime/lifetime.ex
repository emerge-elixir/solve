defmodule Solve.Runtime.Lifetime do
  @moduledoc false
  use GenServer

  # Only whole-app teardown belongs here. This process runs no user code,
  # so a blocked manager cannot prevent it from stopping the graph.
  def start_link(managers, token) do
    {:ok, pid} = GenServer.start_link(__MODULE__, {self(), managers, token})
    {pid, GenServer.call(pid, :table)}
  end

  def register(pid, token), do: GenServer.call(pid, {:register, token}, :infinity)

  def stop({pid, table}, managers) do
    GenServer.stop(pid)
  catch
    :exit, _ ->
      # An untrappable kill skips terminate/2. Only the directory can
      # inherit the private table and finish the same cleanup.
      if :ets.info(table, :owner) == self(), do: shutdown(managers, table)
      :ok
  end

  @impl true
  def init({app, managers, token}) do
    Process.flag(:trap_exit, true)
    table = :ets.new(:lifetime, [:private, {:heir, app, :lifetime}])
    {:ok, %{token: token, managers: managers, table: table}}
  end

  @impl true
  def handle_call(:table, _, s), do: {:reply, s.table, s}

  def handle_call({:register, token}, {pid, _}, %{token: token} = s) do
    :ets.insert(s.table, {pid, Process.monitor(pid)})
    {:reply, :ok, s}
  end

  def handle_call(_, _, s), do: {:reply, {:error, :unsupported_call}, s}

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, s) do
    :ets.delete_object(s.table, {pid, ref})
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s), do: shutdown(s.managers, s.table)

  defp shutdown(managers, table) do
    # A worker killed first can look like a crash, triggering a spurious loss
    # or restart. Wait for every manager to exit before reaping survivors.
    refs =
      for pid <- managers do
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)
        ref
      end

    for ref <- refs do
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      end
    end

    :ets.foldl(fn {pid, _}, _ -> Process.exit(pid, :kill) end, :ok, table)
    :ets.delete(table)
    :ok
  end
end
