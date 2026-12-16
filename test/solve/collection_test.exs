defmodule Solve.CollectionTest do
  use ExUnit.Case, async: true

  alias Solve.Collection

  test "empty/0 returns an empty collection" do
    assert Collection.empty() == %Collection{ids: [], items: %{}}
  end

  test "get/2 and fetch/2 read items by id" do
    collection = %Collection{
      ids: [2, 1],
      items: %{
        1 => %{title: "one"},
        2 => %{title: "two"}
      }
    }

    assert Collection.get(collection, 2) == %{title: "two"}
    assert Collection.get(collection, 3) == nil

    assert Collection.fetch(collection, 1) == {:ok, %{title: "one"}}
    assert Collection.fetch(collection, 3) == :error
  end

  test "to_list/1 follows ids order, not map order" do
    collection = %Collection{
      ids: [3, 1, 2],
      items: %{
        1 => %{title: "one"},
        2 => %{title: "two"},
        3 => %{title: "three"}
      }
    }

    assert Collection.to_list(collection) == [
             {3, %{title: "three"}},
             {1, %{title: "one"}},
             {2, %{title: "two"}}
           ]
  end

  test "Enumerable yields ordered {id, item} tuples" do
    collection = %Collection{
      ids: [2, 1],
      items: %{
        1 => %{title: "one"},
        2 => %{title: "two"}
      }
    }

    assert Enum.count(collection) == 2

    assert Enum.to_list(collection) == [
             {2, %{title: "two"}},
             {1, %{title: "one"}}
           ]

    assert Enum.map(collection, fn {id, item} -> {id, item.title} end) == [
             {2, "two"},
             {1, "one"}
           ]
  end

  test "reorder validates exact keys independently of their values" do
    collection = Collection.new([{1, nil}, {1.0, nil}, {:last, false}])
    reordered = Collection.reorder(collection, [1.0, :last, 1])
    assert Collection.to_list(reordered) === [{1.0, nil}, {:last, false}, {1, nil}]

    for ids <- [[1, 1, :last], [1, 1.0], [1, 1.0, :last, :last], [1, 1.0, :unknown]] do
      assert_raise ArgumentError, ~r/unique permutation/, fn ->
        Collection.reorder(collection, ids)
      end
    end
  end

  test "limited inspection never fetches items past the requested prefix" do
    # The missing tail makes an eager fetch observable without timing assertions.
    collection = %Collection{ids: [1, 2, 3], items: %{1 => :ok}}
    assert inspect(collection, limit: 0, safe: false) == "#Solve.Collection<[...]>"
    assert inspect(collection, limit: 1, safe: false) == "#Solve.Collection<[{...}, ...]>"
  end

  test "limited inspection matches complete list formatting including keyword detection" do
    for entries <- [
          [],
          [a: 1, b: 2, c: nil],
          [{1, :int}, {1.0, :float}, {nil, nil}],
          [{:first, [a: 1, b: 2]}, {:next, 2}, {:third, 3}, {4, 4}],
          [{:first, 1}, {:next, 2}, {__MODULE__, 3}]
        ],
        limit <- [0, 1, 2, 3, 4, :infinity] do
      opts = [limit: limit, safe: false]

      assert inspect(Collection.new(entries), opts) ==
               "#Solve.Collection<#{inspect(entries, opts)}>"
    end
  end

  test "a zero limit retains keyword layout when pretty printing at a narrow width" do
    assert inspect(Collection.new(a: 1, b: 2), limit: 0, pretty: true, width: 10) ==
             "#Solve.Collection<[\n  ...\n]>"
  end

  test "Inspect prints ordered pairs" do
    collection = %Collection{
      ids: [2, 1],
      items: %{
        1 => %{title: "one"},
        2 => %{title: "two"}
      }
    }

    assert inspect(collection) ==
             "#Solve.Collection<[{2, %{title: \"two\"}}, {1, %{title: \"one\"}}]>"
  end
end
