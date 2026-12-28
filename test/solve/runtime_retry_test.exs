defmodule Solve.RuntimeStartTimeoutTest do
  use ExUnit.Case, async: true

  defmodule SlowStart do
    use Solve.Controller

    @impl true
    def init({owner, attempts}, _dependencies) do
      [supervisor | _] = Process.get(:"$ancestors")
      send(owner, {:attempt, self(), supervisor})

      case :atomics.add_get(attempts, 1, 1) do
        n when n < 4 -> exit(:failed)
        4 -> Process.sleep(:infinity)
        _ -> %{}
      end
    end
  end

  defmodule SlowApp do
    use Solve

    @impl true
    def controllers do
      [controller!(name: :slow, module: SlowStart, params: & &1.app_params)]
    end
  end

  @tag :capture_log
  test "a start cannot outlive its attempt budget by timing out past the restart window" do
    Process.flag(:trap_exit, true)
    attempts = :atomics.new(1, [])

    # The fourth attempt times out after the first three failures have expired.
    assert {:error, {:controller_restart_limit_exceeded, :slow, :timeout}} =
             SlowApp.start_link(name: nil, params: {self(), attempts})

    assert :atomics.get(attempts, 1) == 4

    for _ <- 1..4 do
      assert_received {:attempt, child, supervisor}
      refute Process.alive?(child)
      refute Process.alive?(supervisor)
    end
  end
end
