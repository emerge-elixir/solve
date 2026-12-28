defmodule Solve.LifecycleHistoryTest do
  use ExUnit.Case, async: true

  alias Solve.{Lookup, Message}

  defmodule Source do
    use Solve.Controller, events: [:set]
    @impl true
    def init(value, _), do: %{value: value}
    def set(value), do: %{value: value}
  end

  defmodule Ledger do
    use Solve.Controller

    @impl true
    def init({test, name, mode}, _) do
      if mode == :first do
        send(test, {:opening, name, self()})

        receive do
          :open -> :ok
        end
      end

      %{mode: mode, step: 0, sum: 0}
    end

    @impl true
    def deps_changed(state, %{meter: %{value: n}}, {test, name, mode}) do
      if mode == :first and n == 10 do
        send(test, {:blocked, name, self()})

        receive do
          :drain -> :ok
          :crash -> exit(:normal)
        end
      end

      send(test, {:hook, name, self(), n})
      %{state | step: state.step + 1, sum: state.sum + n}
    end
  end

  defmodule Observer do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{}
    @impl true
    def deps_changed(_, deps, {test, name}) do
      value = if name == :single, do: deps.single, else: deps.rows.items[1]
      send(test, {:observed, name, value})
      %{}
    end
  end

  defmodule Graph do
    use Solve

    @impl true
    def controllers do
      [
        controller!(name: :mode, module: Source, params: :off),
        controller!(name: :meter, module: Source, params: 0),
        controller!(
          name: :single,
          module: Ledger,
          dependencies: [:mode, :meter],
          params: &decision(&1, :single)
        ),
        controller!(
          name: :rows,
          module: Ledger,
          variant: :collection,
          dependencies: [:mode, :meter],
          collect: fn ctx -> [{1, decision(ctx, :rows)}] end
        ),
        controller!(
          name: :single_view,
          module: Observer,
          dependencies: [:single],
          params: &{&1.app_params, :single}
        ),
        controller!(
          name: :rows_view,
          module: Observer,
          dependencies: [rows: collection(:rows)],
          params: &{&1.app_params, :rows}
        )
      ]
    end

    defp decision(%{dependencies: deps, app_params: test}, name) do
      mode = deps.mode.value
      send(test, {:decision, name, mode, deps.meter.value})
      if mode != :off, do: {test, name, mode}
    end
  end

  defmodule ShortStop do
    use Solve
    @impl true
    def controllers, do: Enum.map(Graph.controllers(), &%{&1 | stop_timeout: 100})
  end

  @targets [single: :single, rows: {:rows, 1}]

  # Only public entry points and callback observations. Hold the first opening
  # until the entire meter cycle has published, then block its first update.
  # The replacement has to be decided before the old hook is released.
  defp stall(graph, threshold) do
    app = start_supervised!({graph, name: nil, params: self(), publisher_threshold: threshold})
    assert %{value: 0} = Solve.subscribe(app, :meter)
    assert %{value: :off} = Solve.subscribe(app, :mode)

    for {name, target} <- @targets do
      assert nil == Lookup.solve(app, target)
      assert_receive {:observed, ^name, nil}
      assert_receive {:decision, ^name, :off, 0}
    end

    publish(app, :mode, [:first])

    workers =
      for {name, _} <- @targets do
        assert_receive {:opening, ^name, pid}, 1000
        {name, pid, Process.monitor(pid)}
      end

    publish(app, :meter, [10, 20, 30, 0])
    publish(app, :mode, [:second])

    for {_, pid, _} <- workers, do: send(pid, :open)

    for {name, pid, _} <- workers do
      assert_receive {:blocked, ^name, ^pid}, 1000

      assert decisions(name, 6) == [
               {:first, 0},
               {:first, 10},
               {:first, 20},
               {:first, 30},
               {:first, 0},
               {:second, 0}
             ]
    end

    {app, workers}
  end

  defp publish(app, key, values) do
    for value <- values, do: Solve.dispatch(app, key, :set, value)
    expect_source(key, values)
  end

  defp expect_source(key, values) do
    for value <- values do
      assert_receive %Message{payload: %{controller_name: ^key, exposed_state: actual}}, 1000
      assert actual == %{value: value}
    end
  end

  defp decisions(name, count) do
    for _ <- 1..count do
      assert_receive {:decision, ^name, mode, value}, 1000
      {mode, value}
    end
  end

  for threshold <- [1, :infinity] do
    test "orderly replacement drains every lifetime with publisher threshold #{threshold}" do
      {app, workers} = stall(Graph, unquote(threshold))
      modes = [:third, :off, :third, :second]
      readings = List.duplicate([10, 20, 30, 0], 10) |> List.flatten()

      # Independent streams can interleave differently at the two declarations.
      # Check both projections before using that declaration's actual merge.
      jobs =
        for {key, values} <- [mode: modes, meter: readings] do
          Task.async(fn -> Enum.each(values, &Solve.dispatch(app, key, :set, &1)) end)
        end

      Task.await_many(jobs)
      expect_source(:mode, modes)
      expect_source(:meter, readings)
      publish(app, :mode, [:off])
      for {_, pid, _} <- workers, do: send(pid, :drain)

      for {name, pid, ref} <- workers do
        assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, _}}, 1000
        turns = [{:second, 0} | decisions(name, length(modes) + length(readings) + 1)]

        for [{m, n}, {next_mode, next_n}] <- Enum.chunk_every(turns, 2, 1, :discard) do
          assert m == next_mode != (n == next_n)
        end

        assert Enum.dedup(Enum.map(turns, &elem(&1, 0))) == [:second | modes] ++ [:off]
        assert Enum.dedup(Enum.map(turns, &elem(&1, 1))) == [0 | readings]

        check_lifetime(app, name, :first, [0, 10, 20, 30, 0])

        for [{mode, _} | _] = group <- Enum.chunk_by(turns, &elem(&1, 0)) do
          if mode == :off do
            check_update(app, name, nil)
          else
            check_lifetime(app, name, mode, Enum.map(group, &elem(&1, 1)))
          end
        end
      end

      assert_empty()
    end
  end

  for {failure, graph, exit_reason} <- [{:crash, Graph, :normal}, {:expiry, ShortStop, :killed}] do
    test "#{failure} during retirement reports loss instead of an orderly drain" do
      {app, workers} = stall(unquote(graph), 1)

      if unquote(failure == :crash),
        do: Enum.each(workers, fn {_, pid, _} -> send(pid, :crash) end)

      publish(app, :meter, [7])
      publish(app, :mode, [:off])

      for {name, pid, ref} <- workers do
        assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 1000
        assert reason == unquote(exit_reason)
        assert decisions(name, 2) == [{:second, 7}, {:off, 7}]
        check_lifetime(app, name, :first, [0])
        check_update(app, name, nil)
        check_lifetime(app, name, :second, [0, 7])
        check_update(app, name, nil)
      end

      assert_empty()
    end
  end

  defp check_lifetime(app, name, mode, readings) do
    # Item lifetimes can overlap, so order hooks per publishing PID, not globally.
    Enum.reduce(Enum.with_index(readings, 1), {nil, 0}, fn {n, step}, {previous, sum} ->
      pid = check_update(app, name, %{mode: mode, step: step, sum: sum + n})
      assert is_pid(pid) and (step == 1 or previous == pid)
      assert_receive {:hook, ^name, ^pid, actual}
      assert actual == n
      {pid, sum + n}
    end)
  end

  defp check_update(app, name, expected) do
    target = @targets[name]
    assert_receive %Message{payload: %{controller_name: ^target} = update} = msg, 1000
    assert update.exposed_state == expected
    assert %{^app => _} = Lookup.handle_message(msg)
    value = Lookup.solve(app, target)
    assert (value && Map.delete(value, :events_)) == expected
    assert_receive {:observed, ^name, actual}, 1000
    assert actual == expected
    update.pid
  end

  defp assert_empty do
    refute_received {:decision, _, _, _}
    refute_received {:hook, _, _, _}
    refute_received {:observed, _, _}
    refute_received %Message{}
  end
end
