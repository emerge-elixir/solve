defmodule Solve.GeneratedEventTest do
  use ExUnit.Case, async: true

  defmodule Item do
    use Solve.Controller, events: [:length, :put_in, :case, :receive, :__block__, :{}]
    @impl true
    def init(_, _), do: %{}
    def length(n), do: %{n: n}
    def put_in(n, state, _), do: Map.put(state, :n, n)
    def case(n, _), do: %{n: n}
    def receive(n), do: %{n: n}
    def unquote(:__block__)(n), do: %{n: n}
    def unquote(:{})(n), do: %{n: n}
  end

  defmodule App do
    use Solve
    @impl true
    def controllers do
      [
        controller!(
          name: :items,
          module: Item,
          variant: :collection,
          collect: fn _ -> [a: true] end
        )
      ]
    end
  end

  test "imported names and special forms dispatch as ordinary events" do
    app = start_supervised!({App, name: nil})
    target = {:items, :a}
    assert %{} = Solve.subscribe(app, target)

    for name <- [:length, :put_in, :case, :receive, :__block__, :{}] do
      Solve.dispatch(app, target, name, name)

      assert_receive %Solve.Message{
        payload: %{controller_name: ^target, exposed_state: %{n: ^name}}
      }
    end
  end
end
