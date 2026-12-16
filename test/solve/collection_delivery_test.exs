defmodule Solve.CollectionDeliveryTest do
  use ExUnit.Case, async: true

  alias Solve.{Collection, Controller, DependencyUpdate, Lookup, Message}

  defmodule Row do
    use Solve.Controller, events: [:set]
    @impl true
    def init({value, _identity}, _), do: %{value: value}
    def init(layout, _), do: %{value: layout}
    def set(value), do: %{value: value}
  end

  defmodule History do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{history: []}
    @impl true
    def deps_changed(state, values, _), do: %{history: [values | state.history]}
  end

  defmodule App do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :layout, module: Row, params: & &1.app_params),
        controller!(
          name: :rows,
          module: Row,
          variant: :collection,
          dependencies: [:layout],
          collect: & &1.dependencies.layout.value
        ),
        controller!(name: :sink, module: History, dependencies: [all: collection(:rows)]),
        controller!(
          name: :views,
          module: History,
          dependencies: [
            first: collection(:rows),
            positive: collection(:rows, fn _, row -> row.value > 0 end),
            second: collection(:rows)
          ]
        ),
        controller!(
          name: :copies,
          module: History,
          variant: :collection,
          dependencies: [all: collection(:rows)],
          collect: fn ctx ->
            if get_in(ctx.dependencies.all.items, [1, :value]) == 3,
              do: [stable: true, fresh: true],
              else: [stable: true]
          end
        )
      ]
    end
  end

  @entries [{1, {0, :a}}, {1.0, {0, :b}}, {nil, {1, :c}}, {false, {2, :d}}]

  defp start_graph do
    app = start_supervised!({App, name: nil, params: @entries})
    {app, Solve.controller_pid(app, :sink)}
  end

  defp change(app, target, value) do
    pid = Solve.controller_pid(app, target)
    Controller.dispatch(pid, :set, value)
    :sys.get_state(pid)
    :sys.get_state(app).sources.rows
  end

  test "each revision agrees with a full-snapshot controller including hook history" do
    {app, sink} = start_graph()
    initial = :sys.get_state(sink)

    reference =
      start_supervised!(
        {History,
         params: true,
         solve_app: app,
         dependencies: initial.dependencies,
         dependency_versions: initial.dependency_versions,
         generation: 1}
      )

    Controller.subscribe(sink)
    Controller.subscribe(reference)
    reordered = Enum.reverse(@entries)
    replaced = List.replace_at(reordered, 0, {false, {2, :new}})
    edits = for i <- 1..16, do: {{:rows, Enum.at([1, 1.0, nil, false], rem(i, 4))}, i}

    changes = [
      {{:rows, 1}, 3},
      {{:rows, 1}, 3.0},
      {{:rows, 1}, 3.0},
      {:layout, reordered},
      {:layout, replaced},
      {:layout, []},
      {:layout, @entries} | edits
    ]

    for {target, value} <- changes do
      snapshot = change(app, target, value)

      send(
        reference,
        DependencyUpdate.replace(app, :all, snapshot.exposed_state, snapshot.version)
      )

      actual = :sys.get_state(sink)
      expected = :sys.get_state(reference)
      fields = [:state, :exposed_state, :revision, :dependency_versions, :dependencies]
      assert Map.take(actual, fields) === Map.take(expected, fields)
      assert actual.dependencies.all === snapshot.exposed_state
      assert actual.dependency_versions.all == snapshot.version
      views = :sys.get_state(Solve.controller_pid(app, :views))
      assert views.dependencies.first === snapshot.exposed_state
      assert views.dependencies.second === snapshot.exposed_state

      assert views.dependencies.positive ===
               Collection.new(
                 Enum.filter(snapshot.exposed_state, fn {_, row} -> row.value > 0 end)
               )
    end

    assert notifications(sink) === notifications(reference)
    refute notifications(sink) == []
  end

  defp notifications(pid) do
    {:messages, messages} = Process.info(self(), :messages)

    for %Message{payload: %{pid: ^pid, version: {_, revision}, exposed_state: value}} <- messages,
        do: {revision, value}
  end

  test "raw and Lookup observers retain all rows, order and refreshed routes" do
    {app, _} = start_graph()
    raw = Solve.subscribe(app, :rows)
    cached = Lookup.collection(app, :rows)
    old = cached.items[false].events_

    for {target, value} <- [
          {{:rows, 1}, 3},
          {:layout, List.replace_at(@entries, 3, {false, {2, :new}})}
        ] do
      expected = change(app, target, value)
      assert_receive %Message{payload: ^expected} = msg
      assert expected.exposed_state.ids === raw.ids
      assert map_size(expected.routes) == 4
      assert %{^app => _} = Lookup.handle_message(msg)
      installed = Lookup.collection(app, :rows)
      assert installed.ids === raw.ids
      assert installed.items[1].value == 3
      assert installed.items[1.0].value == 0
    end

    refute Lookup.collection(app, :rows).items[false].events_ == old
  end
end
