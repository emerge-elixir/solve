defmodule Solve.CollectionProjection do
  @moduledoc false

  alias Solve.Collection

  # Group exact source/function pairs once, including the closure environment.
  # The first {consumer, key} is a unique, cheap slot shared by the group;
  # the hot path never has to hash a predicate or its captures.
  def slots(specs) do
    inputs =
      for {name, spec} <- specs,
          spec.params not in [nil, false],
          spec.variant == :collection or is_function(spec.params, 1),
          %{source: source, key: key, filter: filter} <- spec.dependency_bindings,
          is_function(filter, 2),
          do: {{source, filter}, {name, key}}

    inputs
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(%{}, fn {_, uses}, slots ->
      if reusable?(uses, specs), do: assign(uses, slots), else: slots
    end)
  end

  # A single use with no other input is normally evaluated only when the
  # collection itself changes. Don't retain a second collection for that.
  defp reusable?([{name, _}], specs), do: match?([_, _ | _], specs[name].dependencies)
  defp reusable?(_shared, _specs), do: true

  defp assign([slot | _] = uses, slots) do
    Enum.reduce(uses, slots, fn {name, key}, acc ->
      Map.update(acc, name, %{key => slot}, &Map.put(&1, key, slot))
    end)
  end

  # One latest version per slot per app. Never reuse a result on an order,
  # membership, route or row revision, even if the child generation matches.
  def fetch(cache, slot, %{version: version, exposed_state: rows}, filter) do
    case cache do
      %{^slot => {^version, projection}} ->
        {projection, cache}

      _ ->
        projection = project(rows, filter)
        {projection, Map.put(cache, slot, {version, projection})}
    end
  end

  def project(collection, filter),
    do: filter_rows(collection.ids, collection.items, filter, [], %{})

  defp filter_rows([], _rows, _filter, ids, items),
    do: %Collection{ids: Enum.reverse(ids), items: items}

  defp filter_rows([id | rest], rows, filter, ids, items) do
    value = Map.fetch!(rows, id)

    if filter.(id, value),
      do: filter_rows(rest, rows, filter, [id | ids], Map.put(items, id, value)),
      else: filter_rows(rest, rows, filter, ids, items)
  end
end
