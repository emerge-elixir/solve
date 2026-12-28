defmodule Solve.CollectionDeliveryTest do
  use ExUnit.Case, async: true

  alias Solve.TestRuntime

  defmodule Row do
    use Solve.Controller, events: [:set]
    @impl true
    def init(n, _), do: %{value: n}
    def set(n), do: %{value: n}
  end

  defmodule History do
    use Solve.Controller
    @impl true
    def init(test, _) when is_pid(test) do
      send(test, {:opening, self()})

      receive do
        :release -> %{history: []}
      end
    end

    def init(_, _), do: %{history: []}
    @impl true
    def deps_changed(state, values, _), do: %{history: [values | state.history]}
  end

  defmodule App do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :meter, module: Row, params: 0),
        controller!(
          name: :panel,
          module: History,
          dependencies: [left: :meter, right: :meter],
          params: fn ctx ->
            send(ctx.app_params, {:decision, ctx.dependencies})
            true
          end
        ),
        controller!(
          name: :rows,
          module: Row,
          variant: :collection,
          collect: fn _ -> [a: 0, b: 0] end
        ),
        controller!(
          name: :copies,
          module: History,
          variant: :collection,
          dependencies: [:meter, rows: collection(:rows)],
          collect: fn ctx -> [copy: ctx.dependencies.meter.value] end
        )
      ]
    end
  end

  test "each decision sees both aliases, while the worker applies them in declaration order" do
    app = start_supervised!({App, name: nil, params: self()})
    Solve.dispatch(app, :meter, :set, 7)
    TestRuntime.settle(app)

    for n <- [0, 7] do
      assert_received {:decision, %{left: %{value: ^n}, right: %{value: ^n}}}
    end

    refute_received {:decision, _}
    %{history: history} = Solve.subscribe(app, :panel)

    assert for(dep <- Enum.reverse(history), do: {dep.left.value, dep.right.value}) ==
             [{0, 0}, {7, 0}, {7, 7}]
  end

  test "a foreign or undeclared alias cannot partially advance a worker" do
    app = start_supervised!({App, name: nil, params: self()})
    worker = TestRuntime.worker(app, :panel)
    token = TestRuntime.state(app, :panel).token
    before = Solve.subscribe(app, :panel)

    for {ref, source, keys} <- [
          {make_ref(), app, [:left, :right]},
          {token, self(), [:left, :right]},
          {token, app, [:left, :unknown]}
        ] do
      GenServer.cast(worker, {:input, ref, source, keys, {1, 1}, %{value: 99}})
    end

    assert Solve.subscribe(app, :panel) == before
    refute_received %Solve.Message{}
  end

  test "an opening retry catches up from its original seed, not just the last row edit" do
    app = start_supervised!({App, name: nil, params: self()})
    Solve.dispatch(app, :meter, :set, self())
    assert_receive {:opening, first}, 1000

    for {id, n} <- [a: 9, b: 8] do
      Solve.dispatch(app, {:rows, id}, :set, n)
      assert :ok = GenServer.call(TestRuntime.manager(app, :rows), :await_inputs)
      assert TestRuntime.state(app, :copies).deps.rows.items[id].value == n
    end

    Process.exit(first, :kill)
    assert_receive {:opening, retry}, 1000
    send(retry, :release)
    TestRuntime.settle(app)
    %{history: history} = Solve.subscribe(app, {:copies, :copy})

    assert for(%{rows: rows} <- history, do: {rows.items.a.value, rows.items.b.value}) ==
             [{9, 8}, {0, 0}]
  end

  defmodule RowJoin do
    use Solve
    @impl true
    def controllers do
      [
        controller!(
          name: :rows,
          module: Row,
          variant: :collection,
          collect: fn _ -> [one: 0] end
        ),
        controller!(
          name: :gate,
          module: Row,
          dependencies: [view: collection(:rows)],
          params: fn ctx ->
            value = ctx.dependencies.view.items.one.value
            if value > 0, do: value
          end
        ),
        controller!(
          name: :joins,
          module: History,
          variant: :collection,
          dependencies: [
            {nil, :gate},
            {false, :gate},
            __struct__: :gate,
            view: collection(:rows, fn _, _ -> true end)
          ],
          collect: fn _ -> [one: true] end
        )
      ]
    end
  end

  test "filtered row edits and publisher replacement treat :__struct__ as a plain alias" do
    app = start_supervised!({RowJoin, name: nil})
    join = TestRuntime.worker(app, {:joins, :one})

    for {target, value, row, gate} <- [
          # The gate stays off for the first edit. Later changes also re-evaluate
          # the filter on the gate's publication, not just on the row's edit.
          {{:rows, :one}, -1, -1, nil},
          {{:rows, :one}, 1, 1, %{value: 1}},
          {{:rows, :one}, 2, 2, %{value: 2}},
          {:gate, 7, 2, %{value: 7}},
          {{:rows, :one}, 0, 0, nil}
        ] do
      Solve.dispatch(app, target, :set, value)
      TestRuntime.settle(app)
      assert TestRuntime.worker(app, {:joins, :one}) == join
      assert %{history: [deps | _]} = Solve.subscribe(app, {:joins, :one})

      assert deps === %{
               nil => gate,
               false => gate,
               __struct__: gate,
               view: Solve.Collection.new(one: %{value: row})
             }
    end
  end
end
