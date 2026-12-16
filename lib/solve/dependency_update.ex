defmodule Solve.DependencyUpdate do
  @moduledoc false

  @enforce_keys [:app, :key, :op]
  defstruct [:app, :key, :op, :id, :value, :ids, :version]

  @type op ::
          :replace
          | :collection_put
          | :collection_delete
          | :collection_reorder
          | {:collection_edit, {0, non_neg_integer()}}
          | {:collection_excluded, {0, non_neg_integer()}}
          | {:collection_repair, reference()}

  @type t :: %__MODULE__{
          app: GenServer.server() | nil,
          key: atom(),
          op: op(),
          id: Solve.Collection.id() | nil,
          value: term(),
          ids: [Solve.Collection.id()] | nil,
          version: Solve.Update.version()
        }

  @spec replace(GenServer.server() | nil, atom(), term(), Solve.Update.version()) :: t()
  def replace(app, key, value, version \\ nil) when is_atom(key) do
    %__MODULE__{app: app, key: key, op: :replace, value: value, version: version}
  end

  @spec collection_put(GenServer.server() | nil, atom(), Solve.Collection.id(), map()) :: t()
  def collection_put(app, key, id, value) when is_atom(key) and is_map(value) do
    %__MODULE__{app: app, key: key, op: :collection_put, id: id, value: value}
  end

  @spec collection_delete(GenServer.server() | nil, atom(), Solve.Collection.id()) :: t()
  def collection_delete(app, key, id) when is_atom(key) do
    %__MODULE__{app: app, key: key, op: :collection_delete, id: id}
  end

  @spec collection_reorder(GenServer.server() | nil, atom(), [Solve.Collection.id()]) :: t()
  def collection_reorder(app, key, ids) when is_atom(key) and is_list(ids) do
    %__MODULE__{app: app, key: key, op: :collection_reorder, ids: ids}
  end
end
