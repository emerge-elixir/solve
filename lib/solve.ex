defmodule Solve do
  @moduledoc """
  Coordinates controller graph validation, lifecycle management, and subscriptions.

  Explicit app dispatch requires `dispatch/4`, including a payload (or `%{}`).
  The implicit `dispatch/2` and `dispatch/3` variants use controller callback context.

  Apps own a manager per declaration. Set `:start_timeout` and `:stop_timeout`
  on individual `Solve.ControllerSpec.controller!/1` declarations in the graph:

      controller!(name: :reports, module: Reports, start_timeout: 10_000, stop_timeout: 2_000)

  Both default to 5,000 ms. The start timeout applies to each initialization
  attempt, with at most three retries. The stop timeout covers the entire
  queue of a retiring worker. On expiry the worker is killed and unfinished
  work is lost. For collections each item gets its own timers.

  Stopping the entire app interrupts outstanding work rather than draining
  each worker. One lifetime guard per app handles this even when a manager
  is blocked. Keep `params` and `collect` callbacks responsive: the worker
  timeouts do not limit those callbacks while the app is running.

  By default a singleton worker delegates public updates to a dedicated
  sender once four distinct PIDs subscribe to that singleton. Pass a positive
  `:publisher_threshold` to `start_link/1` to change the threshold, or
  `publisher_threshold: :infinity` to keep delivery direct. The sender stays
  for that worker's lifetime, even if the audience shrinks. Graph
  dependencies and collections are not counted or delegated.

  Delegation adds an unbounded mailbox and can increase single-update latency.
  The sender drains before loss notification or replacement, which can extend
  recovery beyond worker shutdown. A sender crash ends that worker lifetime;
  like a worker crash, it cannot replay messages lost with the process.

  `use Solve` defines an overridable `child_spec/1` for supervision. It starts the
  app as a permanent worker with ID `{__MODULE__, name}`, where `name` defaults
  to the app module. All child options are passed unchanged to `start_link/1`.
  """

  alias Solve.Collection
  alias Solve.ControllerSpec

  @type controller_name :: ControllerSpec.name()
  @type controller_target :: controller_name() | {controller_name(), Collection.id()}
  @type graph :: [ControllerSpec.t()]
  @type controller_status :: :started | :stopped

  @type runtime_state :: map()

  @callback controllers() :: graph()

  defmacro __using__(_opts) do
    quote do
      @behaviour GenServer
      @behaviour Solve
      import Solve.ControllerSpec, only: [controller!: 1]

      defp collection(source), do: Solve.ControllerSpec.collection(source)
      defp collection(source, filter), do: Solve.ControllerSpec.collection(source, filter)
      defp dispatch(controller_name, event), do: Solve.dispatch(controller_name, event)

      defp dispatch(controller_name, event, payload),
        do: Solve.dispatch(controller_name, event, payload)

      def start_link(opts \\ []) do
        name = Keyword.get(opts, :name, __MODULE__)
        GenServer.start_link(__MODULE__, opts, name: name)
      end

      @doc """
      Returns a permanent worker child specification for this app.
      """
      def child_spec(opts) do
        %{
          id: {__MODULE__, Keyword.get(opts, :name, __MODULE__)},
          start: {__MODULE__, :start_link, [opts]},
          type: :worker,
          restart: :permanent
        }
      end

      defoverridable child_spec: 1

      @impl true
      def init(opts), do: Solve.Runtime.init(__MODULE__, opts)

      @impl true
      def terminate(reason, state), do: Solve.Runtime.terminate(reason, state)

      @impl true
      def handle_call(message, from, state), do: Solve.Runtime.handle_call(message, from, state)

      @impl true
      def handle_cast(message, state), do: Solve.Runtime.handle_cast(message, state)

      @impl true
      def handle_info(message, state), do: Solve.Runtime.handle_info(message, state)
    end
  end

  @doc """
  Subscribes a PID and returns raw exposed state, a collection, or nil.

  For a collection source, apply subsequent update payloads to this seed with
  `Solve.Collection.apply_update/2`. The manager sends membership changes
  and individual rows publish changes to their exposed values.

  Use a controller name or `{collection, id}` as the target, not a worker PID.
  The manager registers the subscriber. A live singleton worker replies with
  its current exposure in mailbox order. This can wait behind a busy worker.
  If the worker exits before replying, the call can time out. A timeout does
  not cancel the subscription. The manager keeps it across worker lifetimes
  until the subscriber exits or unsubscribes. While off or between workers,
  registration returns `nil` and the next opening is delivered as an update.
  Dispatch is asynchronous; subscribing is not a graph-wide completion fence
  and does not wait for previously queued sends to existing subscribers.
  Returns `{:error, :reentrant_subscribe}` without registering interest if the
  target controller is the caller or the requested subscriber.

  Do not call this from a controller during initialization. The app is waiting
  for the controller to start and cannot handle the call, even to reject it.
  """
  @spec subscribe(GenServer.server(), controller_target(), pid()) ::
          map() | nil | {:error, :reentrant_subscribe}
  def subscribe(app, controller_name, subscriber \\ self())

  def subscribe(app, controller_name, subscriber) when is_pid(subscriber) do
    GenServer.call(app, {:subscribe, controller_name, subscriber})
  end

  def subscribe(_app, _controller_name, subscriber) do
    raise ArgumentError, "subscribe/3 expects a pid subscriber, got: #{inspect(subscriber)}"
  end

  @doc """
  Removes a PID's raw subscription to a singleton, collection source, or collection item.

  Subscriptions are not reference counted. Repeating this call is idempotent unless
  another subscribe intervenes. Source and item subscriptions are independent.
  This does not stop the controller, remove graph dependencies, revoke event handles,
  or clear `Solve.Lookup` caches. Warm lookup reads will not resubscribe automatically.

  On `:ok`, the manager has removed the subscription. Already-sent or queued
  messages may still arrive; no final nil update is sent.

  A controller calling this for its own target gets `{:error, :reentrant_unsubscribe}`
  without changing state, unless only explicit app-PID interest is being removed.
  The outer call retains normal `GenServer.call/2` exits. A timeout does not
  cancel an already-sent request; it may execute later.

  Retry only while the intended state is still unsubscribed: a new call removes any
  newer subscription for that PID/target. Names resolve to the current app instance;
  use the original app PID if a retry must not affect a replacement app.
  """
  @spec unsubscribe(GenServer.server(), controller_target(), pid()) ::
          :ok | {:error, :timeout | :reentrant_unsubscribe | {:unsubscribe_failed, term()}}
  def unsubscribe(app, controller_name, subscriber \\ self())

  def unsubscribe(app, controller_name, subscriber) when is_pid(subscriber) do
    GenServer.call(app, {:unsubscribe, controller_name, subscriber})
  end

  def unsubscribe(_app, _controller_name, subscriber) do
    raise ArgumentError, "unsubscribe/3 expects a pid subscriber, got: #{inspect(subscriber)}"
  end

  @spec controller_events(GenServer.server(), controller_target()) :: [atom()] | nil
  def controller_events(app, controller_name) do
    GenServer.call(app, {:controller_events, controller_name})
  end

  @spec controller_variant(GenServer.server(), controller_name()) ::
          ControllerSpec.variant() | nil
  def controller_variant(app, controller_name) do
    GenServer.call(app, {:controller_variant, controller_name})
  end

  @spec dispatch(controller_target(), atom()) :: :ok
  def dispatch(controller_name, event) when is_atom(event) do
    dispatch(controller_name, event, %{})
  end

  @spec dispatch(controller_target(), atom(), term()) :: :ok
  def dispatch(controller_name, event, payload)
      when is_atom(event) and
             (is_atom(controller_name) or
                (is_tuple(controller_name) and tuple_size(controller_name) == 2 and
                   is_atom(elem(controller_name, 0)))) do
    resolve_current_app!()
    |> dispatch(controller_name, event, payload)
  end

  def dispatch(_app, _target, _event) do
    raise ArgumentError, "explicit app dispatch requires dispatch/4, including a payload (or %{})"
  end

  @doc """
  Sends an event to a named controller or `{collection, id}` in the app.

  Dispatch is asynchronous. `:ok` does not mean a worker handled the event.
  The manager routes it to the current worker or ignores it if the target
  is off. To observe the result, subscribe before dispatch and wait for the
  relevant update. An unchanged exposure produces no update.
  """
  @spec dispatch(GenServer.server(), controller_target(), term(), term()) :: :ok
  def dispatch(app, controller_name, event, payload) do
    GenServer.cast(app, {:dispatch, controller_name, event, payload})
  end

  @doc false
  def subscribe_snapshot(app, target, subscriber \\ self(), timeout \\ 5_000) do
    GenServer.call(app, {:snapshot, target, subscriber}, timeout)
  end

  defp resolve_current_app! do
    case Process.get(:solve_app) do
      nil ->
        raise ArgumentError,
              "Solve.dispatch/2 and dispatch/3 require a current solve app; use dispatch/4 for an explicit app"

      app ->
        app
    end
  end
end
