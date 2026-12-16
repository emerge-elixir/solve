defmodule Solve.CompiledGraphTest do
  use ExUnit.Case, async: true

  alias Solve.Controller

  defmodule Source do
    use Solve.Controller, events: [:set, :block]
    @impl true
    def init(_, _), do: %{value: 0}
    def set(n), do: %{value: n}

    def block(owner, state) do
      send(owner, :blocked)

      receive do
        :release -> state
      end
    end
  end

  defmodule Sink do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{seen: []}
    @impl true
    def deps_changed(state, %{input: %{value: n}}, _), do: %{seen: state.seen ++ [n]}
  end

  defmodule Branches do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :left, module: Source),
        controller!(name: :right, module: Source),
        controller!(name: :fixed, module: Sink, dependencies: [input: :left]),
        controller!(
          name: :dynamic,
          module: Sink,
          dependencies: [input: :right],
          params: fn ctx -> ctx.dependencies.input.value < 2 end
        )
      ]
    end
  end

  test "a blocked callback cannot stall another branch or its subscribers" do
    app = start_supervised!({Branches, name: nil})
    left = Solve.controller_pid(app, :left)
    right = Solve.controller_pid(app, :right)
    assert %{seen: [0]} = Solve.subscribe(app, :fixed)
    Controller.dispatch(right, :block, self())

    try do
      assert_receive :blocked
      for n <- 1..16, do: Controller.dispatch(left, :set, n)

      for n <- 1..16 do
        assert_receive %Solve.Message{
          payload: %{controller_name: :fixed, exposed_state: %{seen: seen}}
        }

        assert seen == Enum.to_list(0..n)
      end
    after
      send(right, :release)
    end
  end

  test "an established direct stream reaches the sink before pending retirement" do
    app = start_supervised!({Branches, name: nil})
    source = Solve.controller_pid(app, :right)
    sink = Solve.controller_pid(app, :dynamic)
    :sys.suspend(app)

    try do
      Controller.dispatch(source, :set, 1)
      Controller.dispatch(source, :set, 2)
      :sys.get_state(source)
      assert :sys.get_state(sink).state.seen == [0, 1, 2]
    after
      :sys.resume(app)
    end

    assert Solve.controller_pid(app, :dynamic) == nil
  end

  defmodule Mixed do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :root, module: Source),
        controller!(name: :inactive, module: Source, params: nil, dependencies: [:root]),
        controller!(name: :fixed, module: Source, params: 1, dependencies: [a: :root, b: :root]),
        controller!(
          name: :constant,
          module: Source,
          dependencies: [:root],
          params: fn ctx ->
            send(ctx.app_params, {:constant, ctx.dependencies.root.value})
            true
          end
        ),
        controller!(
          name: :rows,
          module: Source,
          variant: :collection,
          params: true,
          dependencies: [:root],
          collect: fn ctx ->
            send(ctx.app_params, {:rows, ctx.dependencies.root.value})
            [{1, true}]
          end
        ),
        controller!(
          name: :changing,
          module: Source,
          dependencies: [:root],
          params: & &1.dependencies.root
        ),
        controller!(
          name: :leaf,
          module: Source,
          dependencies: [:changing, rows: collection(:rows)]
        )
      ]
    end
  end

  defmodule RowJoin do
    use Solve
    @impl true
    def controllers do
      [
        controller!(
          name: :rows,
          module: Source,
          variant: :collection,
          collect: fn _ -> [one: true] end
        ),
        controller!(
          name: :gate,
          module: Source,
          dependencies: [view: collection(:rows)],
          params: fn ctx -> {:identity, ctx.dependencies.view.items.one.value} end
        ),
        controller!(name: :join, module: Source, dependencies: [:gate, view: collection(:rows)])
      ]
    end
  end

  test "recursive identity changes during a row edit still rebind every input of a join" do
    app = start_supervised!({RowJoin, name: nil})
    old = :sys.get_state(app)
    row = old.targets[{:rows, :one}].pid
    Controller.dispatch(row, :set, 1)
    :sys.get_state(row)
    current = :sys.get_state(app)
    refute current.targets.gate.pid == old.targets.gate.pid
    assert current.targets.join.pid == old.targets.join.pid
    assert current.targets.join.bindings.gate.pid == current.targets.gate.pid
    Controller.dispatch(current.targets.gate.pid, :set, 7)
    :sys.get_state(current.targets.gate.pid)
    join = :sys.get_state(current.targets.join.pid)
    assert join.dependencies.gate.value == 7
    assert join.dependencies.view.items.one.value == 1
    assert join.dependency_versions.view == current.sources.rows.version
    assert join.collection_repairs == %{}
  end

  test "ranked callbacks still run and a replacement rebinds its fixed dependent" do
    app = start_supervised!({Mixed, name: nil, params: self()})
    before = :sys.get_state(app)
    order = Enum.filter(before.dependents_map.root, &(&1 in [:constant, :rows]))
    for tag <- order, do: assert_receive({^tag, 0})
    Controller.dispatch(before.targets.root.pid, :set, 1)
    :sys.get_state(before.targets.root.pid)
    current = :sys.get_state(app)

    for tag <- order do
      assert_receive {callback, 1}
      assert callback == tag
    end

    refute_received {_, 1}

    assert :sys.get_state(current.targets.fixed.pid).dependencies == %{
             a: %{value: 1},
             b: %{value: 1}
           }

    assert current.targets.constant.pid == before.targets.constant.pid
    refute current.targets.changing.pid == before.targets.changing.pid
    assert current.targets.leaf.pid == before.targets.leaf.pid
    assert current.targets.leaf.bindings.changing.pid == current.targets.changing.pid
    row = current.targets[{:rows, 1}].pid
    Controller.dispatch(row, :set, 3)
    :sys.get_state(row)
    :sys.get_state(app)
    assert :sys.get_state(current.targets.leaf.pid).dependencies.rows.items[1].value == 3
  end
end
