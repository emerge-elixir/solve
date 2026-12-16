defmodule Solve.CollectionDelivery do
  @moduledoc false

  alias Solve.{Collection, DependencyUpdate, Update}

  # Only these keys can receive edits or request a snapshot. A filtered alias
  # of the same source must continue to receive its own projection.
  def inputs(specs) do
    for {name, spec} <- specs,
        bindings = unfiltered(spec.dependency_bindings),
        map_size(bindings) > 0,
        into: %{},
        do: {name, bindings}
  end

  defp unfiltered(bindings) do
    for %{kind: :collection, filter: nil, key: key, source: source} <- bindings,
        into: %{},
        do: {key, source}
  end

  # The runtime and the recipient keep different fences: last sent vs last
  # installed. A newer partial update alone is never sufficient for admission.
  def prepare(
        %DependencyUpdate{
          op: {:collection_edit, {0, base}},
          key: key,
          version: {0, next},
          value: row
        } = edit,
        state
      )
      when is_map_key(state.collection_inputs, key) and is_integer(base) and base >= 0 and
             is_integer(next) and next == base + 1 and is_map(row) and not is_struct(row) do
    prepare_edit(edit, {0, base}, state)
  end

  def prepare(
        %DependencyUpdate{
          op: {:collection_repair, token},
          key: key,
          version: {0, r},
          value: %Collection{}
        } = reply,
        state
      )
      when is_reference(token) and is_integer(r) and r >= 0 do
    case state.collection_repairs do
      %{^key => ^token} ->
        # An equal snapshot also finishes repair, without repeating exposure.
        {:ok, %{reply | op: :replace}, clear(state, key)}

      _ ->
        {:ignore, state}
    end
  end

  def prepare(_invalid, state), do: {:ignore, state}

  defp prepare_edit(%{key: key, id: id} = edit, base, state) do
    previous = state.dependency_versions[key]

    cond do
      not Update.newer?(edit.version, previous) or Map.has_key?(state.collection_repairs, key) ->
        {:ignore, state}

      previous === base and match?(%Collection{items: %{^id => _}}, state.dependencies[key]) ->
        {:ok, %{edit | op: :collection_put}, state}

      true ->
        token = make_ref()

        send(
          state.solve_app,
          {:repair_collection, state.controller_name, self(), state.generation, key, token}
        )

        {:ignore, put_in(state.collection_repairs[key], token)}
    end
  end

  def clear(state, key),
    do: %{state | collection_repairs: Map.delete(state.collection_repairs, key)}

  # Reply in the app process, ordered with all its other sends for this key.
  # The requester supplies neither the source nor a subscription destination.
  def repair(state, target, pid, generation, key, token) do
    with %{pid: ^pid, snapshot: %{version: {^generation, _}}} <- state.targets[target],
         %{^key => source} <- state.collection_inputs[source_name(target)] do
      snapshot = Map.fetch!(state.sources, source)

      send(pid, %DependencyUpdate{
        app: self(),
        key: key,
        op: {:collection_repair, token},
        version: snapshot.version,
        value: snapshot.exposed_state
      })
    end
  end

  defp source_name({name, _id}), do: name
  defp source_name(name), do: name
end
