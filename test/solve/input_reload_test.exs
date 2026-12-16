defmodule Solve.InputReloadTest do
  use ExUnit.Case, async: false

  alias Solve.Controller
  alias Solve.InputReloadTest.{Current, Settings}

  defmodule Source do
    use Solve.Controller, events: [:set]
    @impl true
    def init(n, _), do: %{n: n}
    def set(n), do: %{n: n}
  end

  defmodule App do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :catalog, module: Source, params: 1),
        controller!(name: :settings, module: Settings, params: 10),
        controller!(
          name: :items,
          variant: :collection,
          module: Source,
          collect: fn _ -> [{false, 2}] end
        ),
        controller!(
          name: :rows,
          variant: :collection,
          module: Solve.InputReloadTest.Current,
          dependencies: [
            :catalog,
            live: :settings,
            other: :settings,
            all: collection(:items),
            filtered: collection(:items, fn _, row -> row.n > 2 end)
          ],
          collect: fn ctx ->
            send(ctx.app_params, {:collected, ctx.dependencies.catalog.n})
            for id <- 1..(ctx.dependencies.catalog.n + 1), do: {id, id}
          end
        )
      ]
    end
  end

  setup do
    load_settings("")

    load("""
      def init(id, _) do
        if id == 3 do
          if owner = :persistent_term.get(__MODULE__, nil) do
            send(owner, {:initializing, self()})
            receive do :finish -> :ok end
          end
        end
        %{id: id}
      end
      def read({:pause, owner}, state, _) do
        send(owner, :in_callback)
        receive do :finish -> Map.put(state, :finished, true) end
      end
      def read(owner, state, %{live: live}) do
        send(owner, {:old, live.n})
        state
      end
    """)

    on_exit(fn ->
      :persistent_term.erase(Current)

      for mod <- [Current, Settings] do
        :code.purge(mod)
        :code.delete(mod)
        :code.purge(mod)
      end
    end)

    app = start_supervised!({App, name: nil, params: self()})
    first = Solve.controller_pid(app, {:rows, 1})
    second = Solve.controller_pid(app, {:rows, 2})
    assert_receive {:collected, 1}
    assert :sys.get_state(first).dependencies == %{live: %{n: 10}}
    assert :sys.get_state(second).dependencies == %{live: %{n: 10}}
    {:ok, app: app, first: first, second: second}
  end

  test "the first changed event restores siblings without rerunning collect or losing direct data",
       ctx do
    %{app: app, first: first, second: second} = ctx
    settings = Solve.controller_pid(app, :settings)
    :sys.suspend(app)

    try do
      Controller.dispatch(first, :read, self())
      assert_receive {:old, 10}
      load_reader()
      Controller.dispatch(first, :read, self())
      send(first, {:info, self()})
      Controller.dispatch(first, :read, self())
      # Internal handshakes still work while the app is unavailable.
      assert {:ok, _, ref} = Controller.subscribe_dependency(first, self(), :test)
      assert :ok = Controller.unsubscribe(first, ref)
      refute_receive {:read, _, _}, 0
      refute_receive {:info, _}, 0
    after
      :sys.resume(app)
    end

    assert_receive {:read, 1, deps}, 1_000
    assert_receive {:info, ^deps}
    assert_receive {:read, 1, ^deps}
    assert %{catalog: %{n: 1}, live: %{n: 10}, other: %{n: 10}} = deps
    assert deps.all.ids == [false]
    assert deps.filtered.ids == []
    refute_receive {:collected, _}, 0
    assert ^second = Solve.controller_pid(app, {:rows, 2})
    assert :sys.get_state(second).dependencies == deps
    assert :sys.get_state(first).collection_inputs == %{all: :all}
    assert map_size(:sys.get_state(settings).subscribers) == 5

    :sys.suspend(app)

    try do
      publish(settings, 11)

      for row <- [first, second] do
        assert %{live: %{n: 11}, other: %{n: 11}} = :sys.get_state(row).dependencies
      end
    after
      :sys.resume(app)
    end

    publish(Solve.controller_pid(app, {:items, false}), 3)
    assert ^first = Solve.controller_pid(app, {:rows, 1})
    s = :sys.get_state(first)
    assert s.dependencies.all.items[false].n == 3
    assert s.dependencies.filtered.ids == [false]
    assert s.dependency_versions.all == s.dependency_versions.filtered
  end

  test "a source revision restores first, including newly started children and exposed state",
       ctx do
    %{app: app, first: first} = ctx

    load("""
      def init(id, %{catalog: c}), do: %{id: id, initial: c.n}
      def read(_, state, _), do: state
      @impl true
      def expose(state, deps, _), do: Map.put(state, :amount, deps.catalog.n)
    """)

    publish(Solve.controller_pid(app, :catalog), 2)
    assert_receive {:collected, 2}
    assert ^first = Solve.controller_pid(app, {:rows, 1})
    assert %{amount: 2, id: 1} = Controller.subscribe(first)
    assert %{amount: 2, initial: 2, id: 3} = Solve.subscribe(app, {:rows, 3})
    publish(Solve.controller_pid(app, :catalog), 3)
    assert %{amount: 3, id: 1} = Solve.subscribe(app, {:rows, 1})
  end

  test "a restart after reloading seeds the current init callback without an intervening event",
       ctx do
    %{app: app, first: first} = ctx
    load_reader()
    Process.exit(first, :kill)
    assert_receive {:collected, 1}, 1_000
    fresh = Solve.controller_pid(app, {:rows, 1})
    refute fresh == first
    assert %{id: 1, initial: 1} = Controller.subscribe(fresh)
    send(fresh, {:info, self()})
    assert_receive {:info, %{catalog: %{n: 1}}}
  end

  test "an info handler can trigger restoration before a source or event does", ctx do
    load_reader()
    send(ctx.first, {:info, self()})
    assert_receive {:info, %{catalog: %{n: 1}, live: %{n: 10}, other: %{n: 10}}}, 1_000
  end

  test "stale restoration requests and replies cannot change the active plan", ctx do
    %{app: app, first: row} = ctx
    target = {:rows, 1}
    child = :sys.get_state(row)
    {token, keys} = child.input_guard
    before = :sys.get_state(app)

    send(app, {:restore_inputs, target, self(), child.generation, token})
    send(app, {:restore_inputs, target, row, child.generation + 1, token})
    send(app, {:restore_inputs, target, row, child.generation, make_ref()})
    assert :sys.get_state(app) == before

    for {source, gen, guard} <- [
          {self(), child.generation, child.input_guard},
          {app, child.generation + 1, child.input_guard},
          {app, child.generation, {make_ref(), keys}}
        ] do
      GenServer.cast(row, {:restore_inputs, source, gen, guard, %{invalid: nil}, %{}, %{}})
    end

    assert :sys.get_state(row) == child
  end

  test "a public subscription cannot overtake the event waiting for its inputs", ctx do
    load("""
      def init(id, _), do: %{id: id}
      def read(_, state, deps), do: Map.put(state, :amount, deps.catalog.n)
    """)

    :sys.suspend(ctx.app)

    request =
      try do
        Controller.dispatch(ctx.first, :read, self())
        request = :gen_server.send_request(ctx.first, {:subscribe, self()})
        :sys.statistics(ctx.first, :get)
        assert :timeout = :gen_server.wait_response(request, 0)
        request
      after
        :sys.resume(ctx.app)
      end

    assert {:reply, %{amount: 1}} = :gen_server.receive_response(request, 1_000)
  end

  test "changing code in the middle of a batch cannot mix a narrow seed with a new callback",
       ctx do
    :persistent_term.put(Current, self())
    publish(Solve.controller_pid(ctx.app, :catalog), 4)
    assert_receive {:initializing, pid}, 1_000

    load("""
      def init(id, %{catalog: c}), do: %{id: id, initial: c.n}
      def read(_, state, _), do: state
      @impl true
      def expose(state, deps, _), do: Map.put(state, :amount, deps.catalog.n)
    """)

    send(pid, :finish)
    assert ^pid = Solve.controller_pid(ctx.app, {:rows, 3})

    for id <- 1..5 do
      row = Solve.controller_pid(ctx.app, {:rows, id})
      Controller.dispatch(row, :read)
      assert %{id: ^id, amount: 4} = value = Controller.subscribe(row)
      if id > 3, do: assert(value.initial == 4)
      assert map_size(:sys.get_state(row).dependencies) == 5
    end
  end

  test "a compatible reload keeps direct events and local info handlers independent", ctx do
    %{app: app, first: row} = ctx
    before = :sys.get_state(row).input_guard

    load("""
      def init(id, _), do: %{id: id}
      def read({owner, n}, state, %{live: live}, callbacks, id) do
        send(owner, {:new, live.n, callbacks, id, n, Process.get(:solve_app)})
        state
      end
      def handle_info({:local, owner}, state) do
        send(owner, {:local, state.id, Process.get(:solve_app)})
        state
      end
    """)

    :sys.suspend(app)

    try do
      Controller.update_callbacks(row, %{x: 4})
      send(row, {:solve_event, :read, self(), 42})
      send(row, {:local, self()})
      assert_receive {:new, 10, %{x: 4}, 1, 42, ^app}
      assert_receive {:local, 1, ^app}
      assert :sys.get_state(row).input_guard == before
    after
      :sys.resume(app)
    end
  end

  test "an event in progress cannot call a new expose with an old narrow map", ctx do
    Controller.dispatch(ctx.first, :read, {:pause, self()})
    assert_receive :in_callback

    load("""
      def init(id, _), do: %{id: id}
      def read(_, state, _), do: state
      @impl true
      def expose(state, deps, _), do: Map.put(state, :amount, deps.catalog.n)
    """)

    send(ctx.first, :finish)
    assert %{finished: true} = Controller.subscribe(ctx.first)
    Controller.dispatch(ctx.first, :read)
    assert %{finished: true, amount: 1} = Controller.subscribe(ctx.first)
    assert ctx.first == Solve.controller_pid(ctx.app, {:rows, 1})
  end

  test "restoration alone does not run a new hook or publish a phantom exposure", ctx do
    assert %{id: 1} = Controller.subscribe(ctx.first)
    assert %{id: 2} = Controller.subscribe(ctx.second)

    load("""
      def init(id, _), do: %{id: id}
      def read(_, state, _), do: Map.put(state, :ready, true)
      @impl true
      def expose(state, deps, _), do: Map.put(state, :amount, deps.catalog.n)
      @impl true
      def deps_changed(state, %{catalog: catalog, all: all, other: other}, _) do
        sample = {catalog.n, all.ids, other.n}
        Map.update(state, :samples, [sample], &(&1 ++ [sample]))
      end
    """)

    send(ctx.first, {:solve_event, :read})
    assert Controller.subscribe(ctx.first) == %{id: 1, ready: true, amount: 1}
    assert ctx.second == Solve.controller_pid(ctx.app, {:rows, 2})
    assert Controller.subscribe(ctx.second) == %{id: 2}
    assert_receive %Solve.Message{payload: %{exposed_state: %{id: 1, ready: true}}}
    refute_receive %Solve.Message{}, 0
    publish(Solve.controller_pid(ctx.app, :catalog), 2)
    assert %{samples: [{2, [false], 10}]} = Controller.subscribe(ctx.first)
  end

  test "an omitted source changing at reload still drives each real alias in order", ctx do
    load("""
      def init(id, _), do: %{id: id}
      def read(_, state, _), do: state
      @impl true
      def deps_changed(state, %{all: all, filtered: filtered}, _) do
        sample = {all.items[false].n, filtered.ids}
        Map.update(state, :samples, [sample], &(&1 ++ [sample]))
      end
    """)

    publish(Solve.controller_pid(ctx.app, {:items, false}), 3)
    assert_receive {:collected, 1}
    assert ctx.first == Solve.controller_pid(ctx.app, {:rows, 1})
    assert %{samples: [{3, []}, {3, [false]}]} = Controller.subscribe(ctx.first)
  end

  test "a newly opaque source restores ordinary stream registration", ctx do
    settings = Solve.controller_pid(ctx.app, :settings)

    load_settings("""
      @impl GenServer
      def handle_call(:subscribers, _, state), do: {:reply, state.subscribers, state}
    """)

    publish(settings, 11)
    assert_receive {:collected, 1}
    assert settings == Solve.controller_pid(ctx.app, :settings)
    entries = GenServer.call(settings, :subscribers)
    assert map_size(entries) == 5
    assert Enum.count(entries, fn {_, entry} -> entry.kind == {:dependency, :other} end) == 2
    assert :sys.get_state(ctx.first).dependencies.other.n == 11
  end

  test "late monitor confirmations cannot replace new live refs during restoration", ctx do
    settings = Solve.controller_pid(ctx.app, :settings)
    catalog = Solve.controller_pid(ctx.app, :catalog)
    target = {:rows, 3}
    :sys.suspend(settings)

    {row, expected} =
      try do
        Controller.dispatch(settings, :set, 12)
        publish(catalog, 2)
        row = Solve.controller_pid(ctx.app, target)
        old = :sys.get_state(ctx.app).targets[target].binding_retry.sources
        assert old.other.monitor_only
        load_reader()
        Controller.dispatch(row, :read, self())
        assert_receive {:read, 3, %{other: %{n: 10}}}, 3_000
        pending = :sys.get_state(ctx.app).targets[target].binding_retry.sources
        assert pending.live == old.live
        refute Map.has_key?(pending.other, :monitor_only)
        refute pending.other.ref == old.other.ref
        {row, pending}
      after
        :sys.resume(settings)
      end

    :sys.statistics(settings, :get)
    record = :sys.get_state(ctx.app).targets[target]
    assert record.pid == row
    assert record.binding_retry == nil
    assert record.bindings.other == expected.other
    assert record.bindings.live == expected.live
    assert %{other: %{n: 12}, live: %{n: 12}} = :sys.get_state(row).dependencies
    assert map_size(:sys.get_state(settings).subscribers) == 7
  end

  defp load_settings(extra) do
    Code.with_diagnostics(fn ->
      Code.compile_string("""
        defmodule Solve.InputReloadTest.Settings do
          use Solve.Controller, events: [:set]
          @impl true
          def init(n, _), do: %{n: n}
          def set(n), do: %{n: n}
          #{extra}
        end
      """)
    end)
  end

  defp publish(pid, value) do
    Controller.dispatch(pid, :set, value)
    :sys.statistics(pid, :get)
  end

  defp load_reader do
    load("""
      def init(id, %{catalog: c}), do: %{id: id, initial: c.n}
      def read(owner, state, deps) do
        send(owner, {:read, state.id, deps})
        state
      end
      def handle_info({:info, owner}, state, deps) do
        send(owner, {:info, deps})
        state
      end
    """)
  end

  defp load(callbacks) do
    # Capture the expected redefinition warning locally; never change global
    # compiler options or purge the live module before the replacement loads.
    Code.with_diagnostics(fn ->
      Code.compile_string("""
        defmodule Solve.InputReloadTest.Current do
          use Solve.Controller, events: [:read]
          @impl true
          #{callbacks}
        end
      """)
    end)
  end
end
