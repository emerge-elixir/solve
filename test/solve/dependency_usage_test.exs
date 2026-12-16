defmodule Solve.DependencyUsageTest do
  use ExUnit.Case, async: true

  alias Solve.DependencyUsage

  defmodule Unused do
    use Solve.Controller, events: [:change]
    @impl true
    def init(params, _deps), do: %{value: params}
    def change(n, _, _, _, _), do: %{value: n}
    def handle_info(_, state, _inputs), do: state
  end

  defmodule Patterns do
    use Solve.Controller, events: [:read]
    @impl true
    def init(_, %{first: %{value: n}}), do: %{n: n}
    def read(:a, _, %{a: a}), do: a
    def read(_, _, %{b: b}), do: b
    def handle_info(_, _, %{last: value}, _), do: value
  end

  defmodule Reads do
    use Solve.Controller, events: [:sample]
    @impl true
    def init(_, _), do: %{}
    def sample(_, _, deps), do: deps.only
  end

  defmodule Guard do
    use Solve.Controller, events: [:sample]
    @impl true
    def init(_, _), do: %{}
    def sample(_, _, deps) when map_size(deps) > 1, do: %{many: true}
    def sample(_, _, _), do: %{many: false}
  end

  defmodule Match do
    use Solve.Controller, events: [:sample]
    @impl true
    def init(_, _), do: %{}
    def sample(deps, _, deps), do: %{same: true}
    def sample(_, _, _), do: %{same: false}
  end

  defmodule Late do
    defmacro __before_compile__(_) do
      quote do
        defoverridable init: 2
        @impl Solve.Controller
        def init(_, deps), do: deps
      end
    end
  end

  defmodule Injected do
    use Solve.Controller
    @before_compile Late
    @impl true
    def init(_, _), do: %{}
  end

  defmodule Raw do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{}
    @impl GenServer
    def handle_call(:read, _, s), do: {:reply, s.dependencies, s}
  end

  defmodule Terminate do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{}
    @impl GenServer
    def terminate(_, s), do: send(s.params, s.dependencies)
  end

  defmodule Hook do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{}
    @impl true
    def deps_changed(s, _, _), do: Map.update(s, :count, 1, &(&1 + 1))
  end

  defmodule Exposure do
    use Solve.Controller
    @impl true
    def init(_, _), do: %{}
    @impl true
    def expose(s, _, _), do: s
  end

  defmodule Imported do
    use Solve.Controller, events: [:length, :put_in]
    @impl true
    def init(_, _), do: %{}
    def length(n), do: %{n: n}
    def put_in(n, state, _), do: Map.put(state, :n, n)
  end

  defmodule Legacy do
    def __child_keys__, do: []
  end

  test "only ignored variables and unaliased literal map heads narrow the input set" do
    assert DependencyUsage.reads(Unused) == []
    assert Enum.sort(DependencyUsage.reads(Patterns)) == [:a, :b, :first, :last]

    for mod <- [Reads, Guard, Match, Hook, Exposure] do
      assert DependencyUsage.reads(mod) == :all, inspect(mod)
    end
  end

  test "events overlapping imported names keep normal external dispatch" do
    assert DependencyUsage.reads(Imported) == :all
    pid = start_supervised!({Imported, params: true})
    Solve.Controller.dispatch(pid, :length, 1)
    assert %{n: 1} = Solve.Controller.subscribe(pid)
    Solve.Controller.dispatch(pid, :put_in, 2)
    assert %{n: 2} = Solve.Controller.subscribe(pid)
  end

  test "raw GenServer access, later code generation and unrelated modules are opaque" do
    for mod <- [Raw, Terminate, Injected, Legacy] do
      assert DependencyUsage.reads(mod) == :unknown, inspect(mod)
    end
  end
end
