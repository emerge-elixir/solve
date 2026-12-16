defmodule Solve.CollectionDelivery do
  @moduledoc false

  alias Solve.{Collection, DependencyUpdate, Update}

  # Dynamic params and collect already need complete filtered projections.
  # Only fixed singletons can avoid building one. Do not copy predicates to
  # recipients: the app alone evaluates them, including during repair.
  def inputs(specs) do
    for {name, spec} <- specs,
        bindings = eligible_inputs(spec),
        map_size(bindings) > 0,
        into: %{},
        do: {name, bindings}
  end

  defp eligible_inputs(spec) do
    fixed? = spec.variant == :singleton and not is_function(spec.params)

    for %{kind: :collection, filter: filter, key: key} <- spec.dependency_bindings,
        is_nil(filter) or fixed?,
        into: %{},
        do: {key, if(filter, do: :filtered, else: :all)}
  end

  # A single reconciliation can also publish other sources and start children.
  # Match this exact publication and this binding's last seed/send, not just ID.
  def edit(
        %{collection_edit: {name, id, previous, base, version}} = state,
        target_name,
        %{source: name, key: key, filter: filter},
        %{version: version, exposed_state: collection},
        %{version: base}
      ) do
    if match?(%{^key => _}, state.collection_inputs[target_name]) do
      row = Map.fetch!(collection.items, id)

      case membership(filter, id, previous, row) do
        :included ->
          %DependencyUpdate{
            app: self(),
            key: key,
            op: {:collection_edit, base},
            id: id,
            value: row,
            version: version
          }

        :excluded ->
          %DependencyUpdate{
            app: self(),
            key: key,
            op: {:collection_excluded, base},
            id: id,
            version: version
          }

        :changed ->
          nil
      end
    end
  end

  def edit(_state, _target_name, _binding, _source, _old), do: nil

  defp membership(nil, _id, _previous, _row), do: :included

  defp membership(filter, id, previous, row) do
    case {filter.(id, previous), filter.(id, row)} do
      {true, true} -> :included
      {false, false} -> :excluded
      _ -> :changed
    end
  end

  # The runtime and the recipient keep different fences: last sent vs last
  # installed. A newer partial update alone is never sufficient for admission.
  def prepare(
        %DependencyUpdate{op: {kind, {0, base}}, key: key, version: {0, next}} = edit,
        state
      )
      when is_integer(base) and base >= 0 and next === base + 1 and
             is_map_key(state.collection_inputs, key) do
    case {kind, edit.value, state.collection_inputs[key]} do
      {:collection_edit, row, _} when is_map(row) and not is_struct(row) ->
        prepare_edit(edit, {0, base}, state)

      {:collection_excluded, nil, :filtered} ->
        prepare_edit(edit, {0, base}, state)

      _ ->
        {:ignore, state}
    end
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

  defp prepare_edit(%{key: key} = edit, base, state) do
    previous = state.dependency_versions[key]

    cond do
      not Update.newer?(edit.version, previous) or Map.has_key?(state.collection_repairs, key) ->
        {:ignore, state}

      previous === base ->
        normalize_edit(edit, state.dependencies[key], state)

      true ->
        request_repair(key, state)
    end
  end

  defp normalize_edit(
         %{op: {:collection_edit, _}, id: id} = edit,
         %Collection{items: items},
         state
       )
       when is_map_key(items, id),
       do: {:ok, %{edit | op: :collection_put}, state}

  # Advance the version and run exposure through the normal replacement path,
  # without copying the projection or triggering a dependency-value change.
  defp normalize_edit(
         %{op: {:collection_excluded, _}, id: id} = edit,
         %Collection{} = view,
         state
       )
       when not is_map_key(view.items, id),
       do: {:ok, %{edit | op: :replace, value: view}, state}

  defp normalize_edit(edit, _view, state), do: request_repair(edit.key, state)

  defp request_repair(key, state) do
    token = make_ref()

    send(
      state.solve_app,
      {:repair_collection, state.controller_name, self(), state.generation, key, token}
    )

    {:ignore, put_in(state.collection_repairs[key], token)}
  end

  def clear(state, key),
    do: %{state | collection_repairs: Map.delete(state.collection_repairs, key)}
end
