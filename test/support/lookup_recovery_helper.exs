defmodule Solve.LookupRecoveryFixture.Value do
  use Solve.Controller, events: [:set]
  @impl true
  def init(value, _dependencies), do: %{value: value}
  def set(value), do: %{value: value}
end

defmodule Solve.LookupRecoveryFixture.App do
  use Solve
  @impl true
  def controllers do
    [
      controller!(name: :source, module: Solve.LookupRecoveryFixture.Value, params: 1),
      controller!(name: :other, module: Solve.LookupRecoveryFixture.Value, params: 2),
      controller!(name: :off, module: Solve.LookupRecoveryFixture.Value, params: false),
      controller!(
        name: :catalog,
        module: Solve.LookupRecoveryFixture.Value,
        params: [{1, :int}, {1.0, :float}]
      ),
      controller!(
        name: :items,
        module: Solve.LookupRecoveryFixture.Value,
        variant: :collection,
        dependencies: [:catalog],
        collect: fn %{dependencies: %{catalog: %{value: items}}} -> items end
      )
    ]
  end

  # Run through the peer's standard I/O channel even when distribution is down.
  # Wait for actual publications on this node, not just dispatch acceptance.
  def publish_changes(target \\ :source, latest \\ :latest) do
    app = Process.whereis(:lookup_recovery_app)
    Solve.subscribe(app, target)
    Solve.subscribe(app, :items)

    for n <- [10, 20, 30] do
      Solve.dispatch(app, target, :set, n)
      %{value: ^n} = published(app, target)
    end

    Solve.dispatch(app, :catalog, :set, [])
    {:membership, [], %{}} = published(app, :items)
    Solve.dispatch(app, :catalog, :set, [{2, :added}, {1, :reopened}])

    {:membership, [2, 1], _} = published(app, :items)

    Solve.dispatch(app, {:items, 1}, :set, latest)
    {:item, 1, %{value: ^latest}} = published(app, :items)
    :ok
  end

  defp published(app, target) do
    receive do
      %Solve.Message{payload: %{app: ^app, controller_name: ^target, exposed_state: value}} ->
        value
    after
      1_000 -> raise "missing publication for #{inspect(target)}"
    end
  end

  def boot(name \\ :lookup_recovery_app) do
    {:ok, pid} = start_link(name: name)
    Process.unlink(pid)
    pid
  end
end
