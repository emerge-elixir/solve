defmodule Solve.Collection do
  @moduledoc """
  Ordered keyed collection used by Solve collection sources, dependencies, and lookups.
  """

  @enforce_keys [:ids, :items]
  defstruct ids: [], items: %{}

  @type id :: term()

  @type t(item) :: %__MODULE__{
          ids: [id()],
          items: %{required(id()) => item}
        }

  @spec empty() :: t(any())
  def empty, do: %__MODULE__{ids: [], items: %{}}

  @doc """
  Builds an ordered collection from `{id, item}` pairs, rejecting duplicate IDs.

  Prefer `new/1` for bulk construction. Repeatedly appending new IDs with `put/3`
  copies the existing ID list on every insertion. Unlike `put/3`, `new/1` raises
  on duplicate IDs rather than replacing earlier items.
  """
  @spec new(Enumerable.t()) :: t(any())
  def new(entries) do
    {ids, items} =
      Enum.reduce(entries, {[], %{}}, fn {id, item}, {ids, items} ->
        if Map.has_key?(items, id),
          do: raise(ArgumentError, "duplicate collection ID: #{inspect(id)}")

        {[id | ids], Map.put(items, id, item)}
      end)

    %__MODULE__{ids: Enum.reverse(ids), items: items}
  end

  @spec get(t(item), id()) :: item | nil when item: var
  def get(%__MODULE__{items: items}, id), do: Map.get(items, id)

  @spec fetch(t(item), id()) :: {:ok, item} | :error when item: var
  def fetch(%__MODULE__{items: items}, id), do: Map.fetch(items, id)

  @spec to_list(t(item)) :: [{id(), item}] when item: var
  def to_list(%__MODULE__{ids: ids, items: items}) do
    Enum.map(ids, fn id -> {id, Map.fetch!(items, id)} end)
  end

  @doc """
  Applies a raw collection subscription update to the caller's current value.

  Start with `Solve.subscribe/2` and apply each update for the same app and
  collection in delivery order. Membership edits change the ordered IDs and
  supply new rows. An item update replaces one row without reordering it.
  Use `Solve.Lookup.collection/2` for a cache that also tracks row versions.
  """
  @spec apply_update(t(map()), Solve.Update.t()) :: t(map())
  def apply_update(collection, %Solve.Update{kind: :collection, exposed_state: op}) do
    case op do
      %__MODULE__{} = value ->
        value

      {:item, id, value} ->
        if is_map_key(collection.items, id),
          do: %{collection | items: Map.replace!(collection.items, id, value)},
          else: collection

      {:membership, ids, additions} ->
        ids = subscribed_ids(collection, ids, additions)
        patch(collection, ids, Map.new(additions, fn {id, u} -> {id, u.exposed_state} end))
    end
  end

  # A cold read omits already retired PIDs. An earlier structural change
  # still awaiting first exposure can list one as retained, not as an add.
  @doc false
  def subscribed_ids(collection, ids, additions) do
    Enum.filter(ids, &(is_map_key(collection.items, &1) or is_map_key(additions, &1)))
  end

  @doc false
  def patch(collection, :same, puts), do: %{collection | items: Map.merge(collection.items, puts)}

  def patch(collection, ids, puts) do
    items = Map.merge(collection.items, puts)
    %__MODULE__{ids: ids, items: Map.new(ids, fn id -> {id, Map.fetch!(items, id)} end)}
  end

  @doc "Replaces an item without reordering or appends a new ID. Use `new/1` for bulk builds."
  @spec put(t(item), id(), item) :: t(item) when item: var
  def put(%__MODULE__{} = collection, id, item) do
    ids = if Map.has_key?(collection.items, id), do: collection.ids, else: collection.ids ++ [id]
    %__MODULE__{collection | ids: ids, items: Map.put(collection.items, id, item)}
  end

  @spec delete(t(item), id()) :: t(item) when item: var
  def delete(%__MODULE__{} = collection, id) do
    if Map.has_key?(collection.items, id) do
      %__MODULE__{
        collection
        | ids: Enum.reject(collection.ids, &(&1 === id)),
          items: Map.delete(collection.items, id)
      }
    else
      collection
    end
  end

  @doc "Reorders existing items. Raises ArgumentError unless IDs are a unique permutation of the keys."
  @spec reorder(t(item), [id()]) :: t(item) when item: var
  def reorder(%__MODULE__{} = collection, ids) when is_list(ids) do
    unless permutation?(ids, collection.items) do
      raise ArgumentError, "reorder IDs must be a unique permutation of the collection keys"
    end

    %__MODULE__{collection | ids: ids}
  end

  # Removing an ID from the remaining keys rejects duplicates on their second
  # occurrence, even if the corresponding item was nil.
  defp permutation?([], remaining), do: map_size(remaining) == 0

  defp permutation?([id | rest], remaining) do
    case :maps.take(id, remaining) do
      :error -> false
      {_item, next} -> permutation?(rest, next)
    end
  end

  defp permutation?(_, _), do: false

  defimpl Enumerable do
    def reduce(%Solve.Collection{ids: ids, items: items}, acc, fun),
      do: reduce_ids(ids, items, acc, fun)

    defp reduce_ids(_ids, _items, {:halt, acc}, _fun), do: {:halted, acc}

    defp reduce_ids(ids, items, {:suspend, acc}, fun),
      do: {:suspended, acc, &reduce_ids(ids, items, &1, fun)}

    defp reduce_ids([], _items, {:cont, acc}, _fun), do: {:done, acc}

    defp reduce_ids([id | rest], items, {:cont, acc}, fun),
      do: reduce_ids(rest, items, fun.({id, Map.fetch!(items, id)}, acc), fun)

    def member?(collection, {id, item}) do
      case Solve.Collection.fetch(collection, id) do
        {:ok, value} -> {:ok, value === item}
        :error -> {:ok, false}
      end
    end

    def member?(_collection, _value), do: {:ok, false}

    def count(%Solve.Collection{items: items}), do: {:ok, map_size(items)}

    def slice(_collection), do: {:error, __MODULE__}
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(collection, opts) do
      concat([
        "#Solve.Collection<",
        to_doc(entries(collection, opts.limit), opts),
        ">"
      ])
    end

    defp entries(collection, :infinity), do: Solve.Collection.to_list(collection)

    defp entries(collection, limit) do
      {prefix, rest} = Enum.split(collection.ids, max(limit, 0))
      pairs = Solve.Collection.to_list(%{collection | ids: prefix})

      case rest do
        [] -> pairs
        _ -> pairs ++ [truncation_marker(pairs, rest)]
      end
    end

    # List inspection uses one extra element to emit the ellipsis. It checks
    # every key for keyword syntax, so an unseen non-atom can affect the prefix.
    # Only inspect trailing IDs when the visible pairs could be a keyword list.
    defp truncation_marker(pairs, rest) do
      if Inspect.List.keyword?(pairs) and
           Enum.all?(rest, fn id -> Inspect.List.keyword?([{id, nil}]) end),
         do: {:more, nil},
         else: {0, nil}
    end
  end
end
