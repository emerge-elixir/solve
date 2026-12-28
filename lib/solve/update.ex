defmodule Solve.Update do
  @moduledoc """
  Update payload used in `%Solve.Message{type: :update}` envelopes.

  For a singleton or an individual collection item, `exposed_state` is the
  exposed map or `nil`. For a collection source, apply each update to the
  previous collection with `Solve.Collection.apply_update/2` or let
  `Solve.Lookup.collection/2` maintain the view.

  `pid` identifies a publisher, not a stable event destination. Versions
  belong to individual publishers or the membership stream, not to the
  graph as a whole. Leave `event_route`, `routes` and `item_versions` intact
  when forwarding messages to `Solve.Lookup.handle_message/1`.
  """

  @type controller_name :: atom() | {atom(), Solve.Collection.id()}

  @enforce_keys [:app, :controller_name, :exposed_state]
  defstruct [
    :app,
    :controller_name,
    :exposed_state,
    :version,
    :pid,
    :events,
    :event_route,
    :routes,
    :item_versions,
    kind: :item
  ]

  @type version :: {non_neg_integer(), non_neg_integer()} | nil
  @type event_route :: pid() | {pid(), Solve.Collection.id(), reference()}

  @type t :: %__MODULE__{
          app: GenServer.server() | nil,
          controller_name: controller_name(),
          exposed_state: term(),
          version: version(),
          pid: pid() | nil,
          events: [atom()] | nil,
          event_route: event_route() | %{optional(Solve.Collection.id()) => event_route()} | nil,
          routes: map() | nil,
          item_versions: map() | nil,
          kind: :item | :collection
        }

  @doc false
  @spec newer?(version(), version()) :: boolean()
  def newer?(nil, nil), do: true

  def newer?({generation, revision}, previous)
      when is_integer(generation) and generation >= 0 and is_integer(revision) and revision >= 0 do
    previous == nil or {generation, revision} > previous
  end

  def newer?(_version, _previous), do: false

  @doc false
  @spec message(t()) :: Solve.Message.t()
  def message(update), do: %Solve.Message{type: :update, payload: update}

  @spec new(GenServer.server() | nil, controller_name(), term()) :: t()
  def new(app, controller_name, exposed_state)
      when is_atom(controller_name) or is_tuple(controller_name) do
    %__MODULE__{app: app, controller_name: controller_name, exposed_state: exposed_state}
  end
end
