defmodule Solve.LifecycleDeliveryTest do
  use ExUnit.Case, async: false

  alias Solve.Controller

  defmodule Source do
    use Solve.Controller, events: [:set, :count]
    @impl true
    def init(n, _), do: %{n: n}
    def set(n), do: %{n: n}

    def count(owner, s) do
      send(owner, Process.info(self(), :monitors))
      s
    end
  end

  defmodule Row do
    use Solve.Controller, events: [:sample]
    @impl true
    def init(_, %{setting: %{n: n}}), do: %{initial: n}

    def sample(_, state, %{setting: setting, data: data}, callbacks) do
      Map.merge(state, %{rank: callbacks.rank, n: setting.n, item: data.items[false].n})
    end

    def handle_info(:read, state, %{visible: visible}), do: Map.put(state, :ids, visible.ids)
  end

  defmodule Mixed do
    use Solve

    @impl true
    def controllers do
      [
        controller!(name: :switch, module: Source, params: 1),
        controller!(
          name: :settings,
          module: Source,
          dependencies: [:switch],
          params: fn ctx -> ctx.dependencies.switch.n end
        ),
        controller!(name: :catalog, module: Source, params: 1),
        controller!(
          name: :layout,
          module: Source,
          variant: :collection,
          collect: fn _ -> [{nil, 1}] end
        ),
        controller!(
          name: :other,
          module: Source,
          variant: :collection,
          collect: fn _ -> [{false, 1}] end
        ),
        controller!(
          name: :copies,
          variant: :collection,
          module: Row,
          dependencies: [
            :catalog,
            setting: :settings,
            unused: :settings,
            layout: collection(:layout),
            data: collection(:other),
            visible: collection(:other, fn _, row -> row.n > 1 end)
          ],
          params: fn ctx ->
            send(ctx.app_params, {:params, ctx.dependencies})
            ctx.dependencies.catalog.n > 0
          end,
          collect: fn ctx ->
            send(ctx.app_params, {:collect, ctx.dependencies})
            rank = ctx.dependencies.layout.items[nil].n

            for i <- 1..ctx.dependencies.catalog.n,
                do: {i, [params: true, callbacks: %{rank: rank}]}
          end
        )
      ]
    end
  end

  defmodule Capture do
    use Solve.Controller, events: [:read]
    @impl true
    def init(_, _), do: %{}
    def read(_, _, deps), do: %{render: fn -> deps.setting end}
  end

  defmodule CustomSource do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{n: 1}
    defoverridable handle_call: 3
    @impl true
    def handle_call({:subscribe_dependency, _, key} = msg, from, s) do
      send(s.params, {:subscribed, key})
      super(msg, from, s)
    end

    def handle_call(msg, from, s), do: super(msg, from, s)
  end

  defmodule Safety do
    use Solve
    @impl true
    def controllers do
      [
        controller!(name: :catalog, module: Source, params: 1),
        controller!(name: :setting, module: Source, params: 2),
        controller!(name: :custom, module: CustomSource, params: & &1.app_params),
        controller!(
          name: :ignored,
          module: Source,
          variant: :collection,
          dependencies: [:catalog, :custom],
          collect: fn _ -> [{1, true}] end
        ),
        controller!(
          name: :shadow,
          module: Source,
          variant: :collection,
          dependencies: [layout: collection(:ignored)],
          collect: fn ctx -> if ctx.dependencies.layout.items[1].n, do: [{1, true}], else: [] end
        ),
        controller!(
          name: :captures,
          module: Capture,
          variant: :collection,
          dependencies: [:catalog, :setting],
          collect: fn _ -> [{1, true}] end
        )
      ]
    end
  end

  # Exercise the stable-code path without changing the node's boot mode or
  # making any production module sticky. These fixtures belong to this file.
  setup do
    modules = [Source, Row, Capture, CustomSource]
    for mod <- modules, do: true = :code.stick_mod(mod)
    on_exit(fn -> for mod <- modules, do: :code.unstick_mod(mod) end)
    :ok
  end

  test "unused inputs stay in both lifecycle contexts, not in children or row edits" do
    app = start_supervised!({Mixed, name: nil, params: self()})
    child = Solve.controller_pid(app, {:copies, 1})
    settings = Solve.controller_pid(app, :settings)
    catalog = Solve.controller_pid(app, :catalog)
    assert_context(1, 1)
    assert_live(child)
    assert_monitored(catalog, child, true)

    layout = Solve.controller_pid(app, {:layout, nil})

    patterns = [
      {Solve.Runtime, :sync_single_binding, 5},
      {Solve.Runtime, :sync_snapshot_binding, 5}
    ]

    for mfa <- patterns, do: 1 = :erlang.trace_pattern(mfa, true, [:local, :call_count])

    try do
      set(app, layout, 2)
      for mfa <- patterns, do: assert({:call_count, 0} == :erlang.trace_info(mfa, :call_count))
    after
      for mfa <- patterns, do: :erlang.trace_pattern(mfa, false, [:local, :call_count])
    end

    assert_context(1, 2)
    assert_sample(child, 1, 1, 2, 1)
    set(app, Solve.controller_pid(app, {:other, false}), 3)
    assert_context(1, 2)
    assert_sample(child, 1, 1, 2, 3)

    :sys.suspend(app)

    try do
      publish(settings, 5)
      assert_sample(child, 1, 5, 2, 3)
      assert_live(child)
      assert :sys.get_state(child).dependencies.setting.n == 5
    after
      :sys.resume(app)
    end

    assert_context(1, 2)
    set(app, Solve.controller_pid(app, :switch), 7)
    assert settings != Solve.controller_pid(app, :settings)
    assert_context(1, 2)
    assert_sample(child, 1, 7, 2, 3)

    set(app, catalog, 2)
    assert_context(2, 2)
    assert child == Solve.controller_pid(app, {:copies, 1})
    fresh = Solve.controller_pid(app, {:copies, 2})
    assert_sample(fresh, 7, 7, 2, 3)
    assert_live(fresh)
    set(app, catalog, 0)
    assert_receive {:params, %{catalog: %{n: 0}}}
    refute_receive {:collect, _}, 0
    assert_monitored(catalog, child, false)
    assert_monitored(catalog, fresh, false)
    set(app, catalog, 1)
    assert_context(1, 2)
    new = Solve.controller_pid(app, {:copies, 1})
    refute new == child
    assert_live(new)
    assert_sample(new, 7, 7, 2, 3)
  end

  test "an ignored singleton remains monitored but never ships an update to a paused child" do
    app = start_supervised!({Safety, name: nil, params: self()})
    assert_receive {:subscribed, :custom}
    row = Solve.controller_pid(app, {:ignored, 1})
    source = Solve.controller_pid(app, :catalog)
    assert_monitored(source, row, true)
    assert :sys.get_state(row).dependencies == %{custom: %{n: 1}}
    :sys.suspend(row)

    try do
      set(app, source, Enum.to_list(1..10_000))
      assert {:messages, []} = Process.info(row, :messages)
    after
      :sys.resume(row)
    end

    assert :sys.get_state(row).dependencies == %{custom: %{n: 1}}
  end

  test "a single layout source still controls membership without sending child edits" do
    app = start_supervised!({Safety, name: nil, params: self()})
    row = Solve.controller_pid(app, {:ignored, 1})
    child = Solve.controller_pid(app, {:shadow, 1})
    initial = :sys.get_state(child)
    assert initial.dependencies == %{}
    assert initial.dependency_versions == %{}
    assert initial.collection_inputs == %{}

    :sys.suspend(child)

    try do
      set(app, row, 2)
      assert {:messages, []} = Process.info(child, :messages)
    after
      :sys.resume(child)
    end

    set(app, row, false)
    assert Solve.controller_pid(app, {:shadow, 1}) == nil
    set(app, row, true)
    restarted = Solve.controller_pid(app, {:shadow, 1})
    refute restarted == child
    assert :sys.get_state(restarted).dependencies == %{}
  end

  test "monitor acknowledgements omit data and cannot change the kind of an existing ref" do
    {:ok, source} = Source.start_link(params: Enum.to_list(1..10_000), solve_app: self())
    owner = self()
    ref = make_ref()
    request = {:monitor_dependency, {owner, ref}, :catalog}

    assert {:ok, %Solve.Update{pid: ^source, exposed_state: nil} = ack, ^ref} =
             GenServer.call(source, request)

    assert {:ok, ^ack, ^ref} = GenServer.call(source, request)
    assert :failed = Controller.subscribe_dependency(source, {owner, ref}, :catalog)

    assert {:error, :reentrant_subscribe} =
             GenServer.call(source, {:monitor_dependency, {source, make_ref()}, :catalog})

    GenServer.cast(source, {:confirm_dependency, :row, ref})
    assert_receive {:dependency_attached, :row, ^owner, :catalog, ^ref, ^ack}
    assert :ok = Controller.unsubscribe(source, ref)
    assert :sys.get_state(source).subscribers == %{}
    GenServer.stop(source)
  end

  test "a late attachment keeps the live alias but never installs the monitor's nil acknowledgement" do
    app = start_supervised!({Mixed, name: nil, params: self()})
    settings = Solve.controller_pid(app, :settings)
    :sys.suspend(settings)

    {child, pending} =
      try do
        Controller.dispatch(settings, :set, 9)
        set(app, Solve.controller_pid(app, :catalog), 2)
        record = :sys.get_state(app).targets[{:copies, 2}]
        assert_live(record.pid)
        refute is_nil(record.binding_retry)
        {record.pid, record.binding_retry.sources}
      after
        :sys.resume(settings)
      end

    assert pending.unused.monitor_only
    refute pending.unused.ref == pending.setting.ref
    :sys.statistics(settings, :get)
    assert ^child = Solve.controller_pid(app, {:copies, 2})
    record = :sys.get_state(app).targets[{:copies, 2}]
    assert record.binding_retry == nil
    assert record.bindings.unused == pending.unused
    assert record.bindings.setting == pending.setting
    assert_live(child)
    assert_sample(child, 1, 9, 1, 1)

    set(app, Solve.controller_pid(app, :switch), false)
    assert_live(child)
    assert :sys.get_state(child).dependencies.setting == nil
    refute Map.has_key?(:sys.get_state(app).targets[{:copies, 2}].bindings, :unused)
    set(app, Solve.controller_pid(app, :switch), 8)
    assert_live(child)
    assert_sample(child, 1, 8, 1, 1)
  end

  test "a closure reading one field still captures changes to the rest of the map" do
    app = start_supervised!({Safety, name: nil, params: self()})
    target = {:captures, 1}
    child = Solve.controller_pid(app, target)
    assert %{} = Solve.subscribe(app, target)
    Controller.dispatch(child, :read)

    assert_receive %Solve.Message{
      payload: %{controller_name: ^target, exposed_state: %{render: before}}
    }

    set(app, Solve.controller_pid(app, :catalog), 2)
    Controller.dispatch(child, :read)

    assert_receive %Solve.Message{
      payload: %{controller_name: ^target, exposed_state: %{render: after_change}}
    }

    assert before.() == after_change.()
    refute before === after_change
  end

  test "non-sticky children retain full delivery unless running an embedded release" do
    true = :code.unstick_mod(Row)
    app = start_supervised!({Mixed, name: nil, params: self()})
    child = Solve.controller_pid(app, {:copies, 1})
    set(app, Solve.controller_pid(app, :catalog), 2)

    case :code.get_mode() do
      :interactive ->
        assert map_size(:sys.get_state(child).dependencies) == 6
        assert :sys.get_state(child).dependencies.catalog.n == 2

      :embedded ->
        assert_live(child)
    end
  end

  defp assert_context(n, rank) do
    assert_receive {:params, deps}
    assert_receive {:collect, ^deps}
    assert map_size(deps) == 6
    assert deps.setting === deps.unused
    assert deps.catalog.n == n
    assert deps.layout.items[nil].n == rank
  end

  defp assert_monitored(source, child, expected) do
    Controller.dispatch(source, :count, self())
    assert_receive {:monitors, monitors}
    assert {:process, child} in monitors == expected
  end

  defp assert_live(child) do
    s = :sys.get_state(child)
    assert Enum.sort(Map.keys(s.dependencies)) == [:data, :setting, :visible]
    assert Enum.sort(Map.keys(s.dependency_versions)) == [:data, :setting, :visible]
    assert s.collection_inputs == %{data: :all}
  end

  defp assert_sample(child, initial, n, rank, item) do
    Controller.dispatch(child, :sample)
    send(child, :read)

    assert %{initial: ^initial, n: ^n, item: ^item, rank: ^rank, ids: ids} =
             :sys.get_state(child).state

    assert ids == if(item > 1, do: [false], else: [])
  end

  defp publish(source, n) do
    Controller.dispatch(source, :set, n)
    :sys.statistics(source, :get)
  end

  defp set(app, source, n) do
    publish(source, n)
    assert is_pid(Solve.controller_pid(app, :catalog))
  end
end
