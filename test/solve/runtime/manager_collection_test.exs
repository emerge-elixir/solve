defmodule Solve.ManagerCollectionTest do
  use ExUnit.Case, async: true

  alias Solve.{Collection, Lookup, Message, Update}

  defmodule Source do
    use Solve.Controller, events: [:change]
    @impl true
    def init(_, _), do: %{rows: [{1, :a}, {1.0, :b}], n: 0}
    def change({rows, n}), do: %{rows: rows, n: n}
  end

  defmodule Item do
    use Solve.Controller, events: [:pause, :record]
    @impl true
    def init({test, label}, _) do
      if label == :wait do
        send(test, {:waiting, self()})

        receive do
          :release -> :ok
        end
      end

      %{label: label, count: 0}
    end

    @impl true
    def deps_changed(s, %{source: %{n: n}}, {test, label}) do
      send(test, {:input, self(), label, n})
      s
    end

    def pause(test, s) do
      send(test, {:paused, self()})

      receive do
        :resume -> s
      end
    end

    def record({test, n}, s) do
      send(test, {:record, self(), n})
      add(n, s)
    end

    def handle_info({:direct, n}, s), do: add(n, s)
    def add(n, s), do: %{s | count: s.count + n}
  end

  defmodule View do
    use Solve.Controller
    @impl true
    def init({test, :replace}, _) do
      send(test, {:opening, self()})

      receive do
        :release -> nil
      end
    end

    def init(_, _), do: nil
    @impl true
    def expose(_, deps, _) do
      %{
        counts: for(id <- deps.rows.ids, do: deps.rows.items[id].count),
        filtered: deps.selected.ids
      }
    end
  end

  defmodule Plant do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :source, module: Source),
        controller!(
          name: :rows,
          module: Item,
          variant: :collection,
          dependencies: [:source],
          collect: &__MODULE__.rows/1
        ),
        controller!(
          name: :view,
          module: View,
          dependencies: [
            :source,
            rows: collection(:rows),
            selected: collection(:rows, &__MODULE__.selected?/2)
          ],
          params: &__MODULE__.observe/1
        )
      ]
    end

    def rows(%{dependencies: %{source: source}, app_params: test}) do
      for {id, label} <- source.rows, do: {id, {test, label}}
    end

    def selected?(_, row), do: row.count > 0

    def observe(%{
          dependencies: %{source: source, rows: rows, selected: selected},
          app_params: test
        }) do
      send(
        test,
        {:view, source.n,
         for(id <- rows.ids, do: {id, rows.items[id].label, rows.items[id].count}), selected.ids}
      )

      if source.n == :replace, do: {test, :replace}, else: true
    end
  end

  setup do
    app = start_supervised!({Plant, name: nil, params: self()}, restart: :temporary)

    %{owners: owners} = :sys.get_state(app)
    assert_receive {:view, 0, [{1, :a, 0}, {1.0, :b, 0}], []}
    %{app: app, owner: owners.rows, owners: owners}
  end

  defp push(app, rows, n), do: Solve.dispatch(app, :source, :change, {rows, n})

  # A direct source revision and each collection edit now produce separate
  # decisions. Check both complete histories without ordering the two paths.
  defp assert_views(ticks, rows) do
    first = {hd(ticks), hd(rows)}

    views =
      for _ <- 1..(length(ticks) + length(rows) - 2) do
        assert_receive {:view, n, items, selected}, 1000
        assert selected === for({id, _, count} <- items, count > 0, do: id)
        {n, items}
      end

    assert Enum.dedup(Enum.map([first | views], &elem(&1, 0))) == ticks
    assert Enum.dedup(Enum.map([first | views], &elem(&1, 1))) === rows
    refute_received {:view, _, _, _}
  end

  defp update(app) do
    assert_receive %Message{
                     payload:
                       %Update{app: ^app, controller_name: :rows, kind: :collection} = update
                   } = msg,
                   1500

    refute match?(%Collection{}, update.exposed_state)
    assert %{^app => %{collections: [:rows]}} = Lookup.handle_message(msg)
    assert %{} == Lookup.handle_message(msg)
    update.exposed_state
  end

  test "raw subscribers can fold edits and subscribe to one row independently", %{
    app: app,
    owner: owner
  } do
    start = Solve.subscribe(app, :rows)
    assert %{count: 0} = Solve.subscribe(app, {:rows, 1})
    p = Solve.TestRuntime.worker(app, {:rows, 1})
    :sys.suspend(owner)

    # Both subscriptions receive the live row directly, without the manager.
    next =
      try do
        send(p, {:direct, 2})

        assert_receive %Message{
          payload: %{controller_name: {:rows, 1}, pid: ^p, exposed_state: %{count: 2}}
        }

        assert_receive %Message{payload: %{controller_name: :rows, pid: ^p} = item}
        assert {:item, 1, %{count: 2}} = item.exposed_state
        Collection.apply_update(start, item)
      after
        :sys.resume(owner)
      end

    assert next.items[1].count == 2
    push(app, [{1.0, :b}, {1, :a}], 1)

    assert_receive %Message{
                     payload:
                       %{controller_name: :rows, exposed_state: {:membership, [1.0, 1], puts}} =
                         edit
                   },
                   1000

    assert map_size(puts) == 0
    assert Collection.apply_update(next, edit) === Solve.subscribe(app, :rows)
    assert :ok == Solve.unsubscribe(app, :rows)
    send(p, {:direct, 3})
    assert_receive %Message{payload: %{controller_name: {:rows, 1}, exposed_state: %{count: 5}}}
    assert :ok == Solve.unsubscribe(app, {:rows, 1})
    assert :ok == GenServer.call(owner, :await_inputs)
    refute_received %Message{}
    assert Solve.subscribe(app, :rows).items[1].count == 5
    send(p, {:direct, 7})

    assert_receive %Message{
      payload: %{controller_name: :rows, exposed_state: {:item, 1, %{count: 12}}}
    }

    refute_received %Message{payload: %{controller_name: {:rows, 1}}}
  end

  for size <- [2, 32, 33] do
    test "reordering #{size} rows releases the previous ID's binary backing", %{app: app} do
      slice = binary_part(:binary.copy(<<42>>, 1_048_576), 8, 128)
      copy = :binary.copy(slice)
      others = for n <- 2..unquote(size), do: {n, :other}
      push(app, [{slice, :same} | others], 1)
      Solve.TestRuntime.settle(app)
      before = Solve.subscribe_snapshot(app, :rows)
      assert :binary.referenced_byte_size(hd(before.exposed_state.ids)) == 1_048_576

      push(app, others ++ [{copy, :same}], 2)
      Solve.TestRuntime.settle(app)
      after_reorder = Solve.subscribe_snapshot(app, :rows)
      assert after_reorder.routes === before.routes
      rows = after_reorder.exposed_state
      assert List.last(rows.ids) == copy

      for ids <- [rows.ids, Map.keys(rows.items), Map.keys(after_reorder.routes)] do
        assert :binary.referenced_byte_size(Enum.find(ids, &(&1 == copy))) == 128
      end
    end
  end

  # Delay the worker's value independently of the manager's ordered marker.
  defp intercept_row(app) do
    row = Solve.TestRuntime.worker(app, {:rows, 1})
    test = self()

    :sys.replace_state(row, fn %{row_stream: {table, _}} = s ->
      %{s | row_stream: {table, [test]}}
    end)

    row
  end

  test "late direct packets rendezvous with the matching row revision, not the latest value", %{
    app: app,
    owner: owner,
    owners: owners
  } do
    Lookup.collection(app, :rows)
    row = intercept_row(app)
    send(row, {:direct, 10})
    send(row, {:direct, 20})
    assert_receive {:row, _, :rows, ^row, {_, 1}, %{count: 10}} = first
    assert_receive {:row, _, :rows, ^row, {_, 2}, %{count: 30}} = second
    assert :ok == GenServer.call(owner, :await_inputs)
    assert {:item, 1, %{count: 10}} = update(app)
    assert {:item, 1, %{count: 30}} = update(app)
    send(owners.view, second)
    assert map_size(:sys.get_state(owners.view).rows) == 1
    refute_received {:view, _, _, _}
    send(owners.view, first)

    for sum <- [10, 30] do
      assert_receive {:view, 0, [{1, :a, ^sum}, {1.0, :b, 0}], [1]}, 1000
    end

    assert :ok == GenServer.call(owners.view, :await_inputs)
    assert %{rows: rows, markers: markers} = :sys.get_state(owners.view)
    assert rows == %{} and markers == %{}
  end

  test "a delayed row value cannot start a second worker during singleton replacement", %{
    app: app,
    owner: owner,
    owners: owners
  } do
    row = intercept_row(app)
    send(row, {:direct, 10})
    assert_receive {:row, _, :rows, ^row, _, _} = delayed
    assert :ok == GenServer.call(owner, :await_inputs)
    assert Map.has_key?(:sys.get_state(owners.view).markers, :rows)
    push(app, [{1, :a}, {1.0, :b}], :replace)
    assert_receive {:view, :replace, [{1, :a, 0}, {1.0, :b, 0}], []}
    assert_receive {:opening, next}
    send(owners.view, delayed)
    assert Map.keys(:sys.get_state(owners.view).workers) == [next]
    refute_received {:view, _, _, _}
    send(next, :release)
    assert_receive {:view, :replace, [{1, :a, 10}, {1.0, :b, 0}], [1]}
    assert :ok == GenServer.call(owners.view, :await_inputs)
    assert Solve.TestRuntime.worker(app, :view) == next
    assert Solve.subscribe(app, :view).counts == [10, 0]
    refute_received {:opening, _}
  end

  test "cold item reads keep the opening version across retry and unrelated launches",
       %{app: app, owner: owner} do
    key = {:rows, 1}
    Solve.dispatch(app, key, :pause, self())
    assert_receive {:paused, old}
    push(app, [{1, :wait}, {1.0, :b}], 1)
    assert_receive {:waiting, first}
    gap = Solve.subscribe_snapshot(app, key)
    assert %Update{pid: nil, event_route: nil, exposed_state: nil, version: {before, 0}} = gap

    Process.exit(first, :kill)
    assert_receive {:waiting, retry}, 1000
    send(retry, :release)
    assert_receive {:input, ^retry, :wait, 1}
    push(app, [{1, :wait}, {1.0, :b}, {2, :other}], 2)
    assert_receive {:input, _, :other, 2}
    Solve.dispatch(app, key, :record, {self(), 7})
    assert_receive {:record, ^retry, 7}
    assert :sys.get_state(retry).exposed_state.count == 7

    # The successor already produced a row edit, but its predecessor is still
    # draining. Neither PID is a valid seed for a new subscriber yet.
    assert Solve.subscribe_snapshot(app, key) === gap
    assert Solve.subscribe(app, :rows).ids === [1.0]
    assert Lookup.solve(app, key) == nil
    send(old, :resume)
    assert :ok == GenServer.call(owner, :await_inputs)

    gen = before + 1

    for {revision, count} <- [{0, 0}, {1, 7}] do
      assert_receive %Message{payload: %Update{controller_name: ^key} = u} = msg
      assert u.pid == retry
      assert u.version == {gen, revision}
      assert %{^app => _} = Lookup.handle_message(msg)
      assert Lookup.solve(app, key).count == count
      if revision == 1, do: assert(Solve.subscribe_snapshot(app, key) === u)
    end
  end

  test "overlapping generations route cached actions to the current PID and keep direct events local",
       %{app: app, owner: owner, owners: owners} do
    initial = Lookup.collection(app, :rows)
    old = Solve.TestRuntime.worker(app, {:rows, 1})
    {^owner, _} = binding = Lookup.event(initial.items[1], :record)
    Solve.dispatch(app, {:rows, 1}, :pause, self())
    assert_receive {:paused, ^old}
    Lookup.dispatch(binding, {self(), 3})
    :sys.get_state(owner)
    Solve.Controller.dispatch(old, :record, {self(), 4})
    push(app, [{1, :next}, {1.0, :b}], 1)
    assert_receive {:input, next, :next, 1}, 500
    Solve.dispatch(app, {:rows, 1}, :record, {self(), 11})
    assert_receive {:record, ^next, 11}, 500
    push(app, [{1, :last}, {1.0, :b}], 2)
    assert_receive {:input, last, :last, 2}, 500
    assert Process.alive?(old)
    assert last == Solve.TestRuntime.worker(app, {:rows, 1})
    Lookup.dispatch(binding, {self(), 99})
    assert_receive {:record, ^last, 99}
    refute_received %Message{}
    send(old, :resume)
    assert :ok == GenServer.call(owner, :await_inputs)
    assert :ok == GenServer.call(owners.view, :await_inputs)
    assert_receive {:record, ^old, 3}
    assert_receive {:record, ^old, 4}
    refute_received {:record, _, 99}
    assert {:item, 1, %{count: 3}} = update(app)
    assert {:item, 1, %{count: 7}} = update(app)
    assert {:membership, _, %{1 => %{pid: ^next}}} = update(app)
    assert {:item, 1, %{count: 11}} = update(app)
    assert {:membership, _, %{1 => %{pid: ^last}}} = update(app)
    assert {:item, 1, %{count: 99}} = update(app)
    assert Lookup.collection(app, :rows).items[1].label == :last

    rows =
      for {label, sum} <- [
            {:a, 0},
            {:a, 3},
            {:a, 7},
            {:next, 0},
            {:next, 11},
            {:last, 0},
            {:last, 99}
          ],
          do: [{1, label, sum}, {1.0, :b, 0}]

    assert_views([0, 1, 2], rows)
    refute Process.alive?(old)
    refute Process.alive?(next)
  end

  test "removal invalidates the action before delayed membership publication", %{
    app: app,
    owner: owner
  } do
    rows = Lookup.collection(app, :rows)
    old = Lookup.event(rows.items[1], :record, self())
    stable = Lookup.event(rows.items[1.0], :record, self())
    Solve.dispatch(app, {:rows, 1}, :pause, self())
    assert_receive {:paused, retiring}
    push(app, [{1.0, :b}], 1)
    assert_receive {:input, kept, :b, 1}
    Lookup.dispatch(old, 9)
    push(app, [{1, :new}, {1.0, :b}], 2)
    assert_receive {:input, next, :new, 2}
    Lookup.dispatch(old, 10)
    Lookup.dispatch(stable, 11)
    assert_receive {:record, ^kept, 11}
    assert {:item, 1.0, %{count: 11}} = update(app)
    assert Lookup.event(Lookup.collection(app, :rows).items[1], :record, self()) == old
    send(retiring, :resume)
    assert :ok == GenServer.call(owner, :await_inputs)
    refute_received {:record, _, _}
    assert {:membership, [1.0], _} = update(app)
    assert {:membership, [1, 1.0], _} = update(app)
    fresh = Lookup.event(Lookup.collection(app, :rows).items[1], :record, self())
    refute fresh == old
    Lookup.dispatch(fresh, 12)
    assert_receive {:record, ^next, 12}
    assert {:item, 1, %{count: 12}} = update(app)
  end

  test "an unresolved item retries its own opening without retargeting a later instance",
       %{app: app, owner: owner, owners: owners} do
    Lookup.collection(app, :rows)
    push(app, [{1, :wait}], 1)
    assert_receive {:waiting, first}
    push(app, [{1, :next}], 2)
    assert_receive {:input, next, :next, 2}
    assert next == Solve.TestRuntime.worker(app, {:rows, 1})
    Process.exit(first, :kill)
    assert_receive {:waiting, retry}, 1000
    assert retry != first
    assert retry != next
    assert next == Solve.TestRuntime.worker(app, {:rows, 1})
    assert_views([0, 1, 2], [[{1, :a, 0}, {1.0, :b, 0}]])
    send(retry, :release)
    assert :ok == GenServer.call(owner, :await_inputs)
    assert :ok == GenServer.call(owners.view, :await_inputs)
    assert_receive {:input, ^retry, :wait, 1}
    assert {:membership, [1], %{1 => %{pid: ^retry}}} = update(app)
    assert {:membership, [1], %{1 => %{pid: ^next}}} = update(app)
    assert_views([2], [[{1, :a, 0}, {1.0, :b, 0}], [{1, :wait, 0}], [{1, :next, 0}]])
    refute Process.alive?(retry)
    assert [_] = :sys.get_state(owner).restart_history[{:rows, 1}]
  end

  @tag capture_log: true
  test "an unresolved first exposure still exhausts the item restart budget", %{app: app} do
    ref = Process.monitor(app)
    push(app, [{1, :wait}], 1)

    for _ <- 1..4 do
      assert_receive {:waiting, p}, 1000
      Process.exit(p, :kill)
    end

    assert_receive {:DOWN, ^ref, :process, ^app,
                    {:controller_restart_limit_exceeded, {:rows, 1}, :killed}},
                   1500

    assert_receive {:view, 1, [{1, :a, 0}, {1.0, :b, 0}], []}
    refute_received {:view, _, _, _}
  end
end
