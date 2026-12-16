defmodule Solve.Controller do
  @moduledoc """
  In Solve your main building block is the controller. Controllers are composed in the
  app state graph, and they can depend on each other. UI can subscribe to the controller
  state. Each controller has its own internal state, and each controller has read access
  to the exposed state of its dependencies.

  Controllers are implemented as `GenServer`s.

  ## Responsibilities

  - Manage internal user state
  - Handle UI events
  - Refresh cached dependency state when dependencies change
  - Track observers (both UIs and other controllers)
  - Send state updates directly to observers
  - Monitor observer processes and clean them up

  ## Direct Communication

  Controllers communicate directly with subscribers using `%Solve.Message{}` envelopes
  with `%Solve.Update{}` payloads.

  ## Example Controller

      defmodule MyApp.CounterController do
        use Solve.Controller, events: [:increment, :decrement, :reset]

        @impl true
        def init(_init_params, _dependencies) do
          %{count: 0, private_data: "secret"}
        end

        @impl true
        def expose(state, _dependencies, _init_params) do
          %{count: state.count}
        end

        def increment(_payload, state) do
          %{state | count: state.count + 1}
        end

        def decrement(_payload, state) do
          %{state | count: state.count - 1}
        end

        def reset(_payload) do
          %{count: 0, private_data: "secret"}
        end
      end

  ## With Dependencies

      defmodule MyApp.ComputedController do
        use Solve.Controller, events: []

        @impl true
        def init(_init_params, _dependencies) do
          %{multiplier: 10}
        end

        @impl true
        def expose(state, dependencies, _init_params) do
          source_value = get_in(dependencies, [:source, :count]) || 0
          %{result: source_value * state.multiplier}
        end
      end

  ## Stateful Dependency Computation

  Implement `c:deps_changed/3` to update user state before exposure when dependencies
  change. The sequence at startup is `init/2`, `deps_changed/3`, then `expose/3`.
  Later accepted dependency-value changes run `deps_changed/3` followed by `expose/3`.
  The returned user state is retained for subsequent callbacks, so incremental
  aggregates and input cursors can live in controller state rather than an external cache.

  The callback receives the complete dependency map, using local alias keys and
  complete collection snapshots. It is not a transport-message or collection-item
  callback. Keep any previous input needed for incremental work in user state.

  Ordinary events and user `handle_info` calls do not run this hook. Neither do
  stale updates or newer versions with exactly equal dependency values. A source
  replacement with identical data is not a value change; expose source identity
  explicitly if it matters to the computation. Updates are ordered within this
  controller, not atomically across the graph. Stopped dependencies may be `nil`.

  `deps_changed/3` runs in Solve app context, like event handlers. Prefer state
  transformations; synchronous calls back to the app during startup can deadlock.
  Exceptions follow normal controller failure/restart handling. A restarted
  controller initializes from its current dependency snapshot, not its old state.
  The callback name `:deps_changed` is reserved and cannot be declared in `events:`.

  ## Dependencies used only for collection layout

  `params/1` and `collect/1` always receive the complete dependency context.
  Solve can avoid copying an unused input, such as a catalog used to
  determine row order, into every collection child. Ignored
  arguments and literal map patterns such as `%{settings: settings}` can
  establish which values a child needs. Reading the dependency map itself,
  overriding `expose/3` or `deps_changed/3`, or ambiguous definitions keep
  full delivery. No additional declaration is needed.

  This works in both interactive and embedded code-loading modes. If a
  recompiled callback needs different inputs, Solve restores full delivery
  for that collection before running the callback. This is not a general
  hot-upgrade mechanism: restart the Solve app when changing the graph,
  event declarations, state schema or underlying GenServer implementation.

  ## Params and Callbacks

  `init_params` can have any shape, but it must be truthy. If it is `nil` or `false`, the
  controller stops with `{:invalid_init_params, controller_name, value}`.

  `callbacks` is a plain map passed only to declared event handlers. Event handlers can be
  defined with arity `1` through `5`, and Solve passes the leading runtime inputs the handler
  asks for:

      event_name(event_payload)
      event_name(event_payload, state)
      event_name(event_payload, state, dependencies)
      event_name(event_payload, state, dependencies, callbacks)
      event_name(event_payload, state, dependencies, callbacks, init_params)

  Declaring the same event at multiple arities is a compile error.

  Senders can append a runtime payload to a direct event binding returned by
  `Solve.Lookup.event/2` or `Solve.Lookup.event/3`. With no fixed argument, the
  handler receives the runtime payload. With both a fixed argument and a runtime
  payload, it receives `{argument, payload}` as its first input; the remaining
  inputs (state, dependencies, callbacks and init params) are unchanged. Without
  an appended payload, a fixed argument is delivered unchanged.

  ## Subscription Helpers

  - `subscribe(controller, subscriber \\ self())` registers the subscriber and returns the
    current exposed state synchronously.
  - `dispatch(controller, event, payload \\ %{})` sends an event to the controller.

  Controllers can also define a Solve-style `handle_info` callback to react to non-Solve
  messages such as PubSub notifications, timer messages, or process monitors set up in
  `init/2`.

  `handle_info` uses the same leading-subset convention as events and returns the next
  user state directly:

      handle_info(message, state)
      handle_info(message, state, dependencies)
      handle_info(message, state, dependencies, callbacks)
      handle_info(message, state, dependencies, callbacks, init_params)

  In normal app code, prefer `Solve.dispatch/4` so dispatch goes through the `Solve`
  runtime and stays aligned with controller lifecycle changes. `Solve.Controller.dispatch/3`
  is the low-level primitive for callers that already have a controller pid.

  Solve reserves these message shapes for controller internals and they will not be
  forwarded to controller-defined `handle_info` clauses:

  - `{:solve_event, event}`
  - `{:solve_event, event, payload}`
  - `{:solve_event, event, argument, payload}` (delivers `{argument, payload}`)
  - `%Solve.Message{}`
  - `%Solve.DependencyUpdate{}`
  - subscriber monitor `{:DOWN, ref, :process, pid, reason}` messages owned by Solve

  ## Exposed State

  A running controller must expose a plain map. `nil` is reserved for the Solve runtime
  to mean that a controller is currently off/stopped. The `:events_` key is reserved for
  `Solve.Lookup` augmentation and should not be returned from `expose/3`.

  ## Using Structs for State

  Controller user state can be any term. Structs are often a good choice because they
  provide better documentation and tooling, but they are not required.
  """

  require Logger
  alias Solve.Collection
  alias Solve.CollectionDelivery
  alias Solve.DependencyUpdate
  alias Solve.SubscriberIndex
  alias Solve.Update

  @genserver_start_options [:name, :timeout, :debug, :spawn_opt, :hibernate_after]

  @type state :: any()
  @type dependencies :: %{optional(atom()) => map() | Collection.t(map()) | nil}
  @type callbacks :: map()
  @type init_params :: any()
  @type dependency_encoder :: (map() -> term())

  @doc """
  Initializes the controller user state.

  `init_params` can have any truthy shape. `dependencies` contains cached exposed state
  from upstream controllers.
  """
  @callback init(init_params(), dependencies()) :: state()

  @doc """
  Computes the exposed state visible to subscribers and dependent controllers.

  Defaults to returning the full user state. Running controllers must return a plain map.
  """
  @callback expose(state(), dependencies(), init_params()) :: map()

  @doc """
  Updates user state from the current dependency snapshot before exposure.

  Runs once after `init/2` (even with no dependencies), and after each accepted
  update that changes a dependency value under exact comparison (`!==`). The
  result becomes the controller's stored user state and is passed to `expose/3`.
  Return user state directly, not a GenServer response tuple.

  Defaults to returning the state unchanged. This hook does not run after ordinary
  events or external messages, or for duplicate, stale or equal-valued dependency
  updates. A private-state change is retained even when exposure does not change
  and no update is broadcast.
  """
  @callback deps_changed(state(), dependencies(), init_params()) :: state()

  @optional_callbacks expose: 3, deps_changed: 3

  defmacro __using__(opts) do
    events = validate_events_option!(opts, __CALLER__)

    quote bind_quoted: [events: events] do
      Solve.DependencyUsage.register(__MODULE__)
      use GenServer

      @behaviour Solve.Controller
      @before_compile Solve.Controller
      @solve_controller_events events
      Module.register_attribute(__MODULE__, :solve_controller_user_deps_changed, persist: true)

      Module.register_attribute(__MODULE__, :solve_controller_user_handle_info_arities,
        accumulate: true
      )

      @impl Solve.Controller
      def expose(state, _dependencies, _init_params), do: state

      @impl Solve.Controller
      def deps_changed(state, _dependencies, _init_params), do: state

      def __events__, do: @solve_controller_events

      def start_link(opts \\ []) do
        Solve.Controller.start_link(__MODULE__, opts)
      end

      @impl GenServer
      def init(opts), do: Solve.Controller.__init__(__MODULE__, opts, __solve_local_callbacks__())

      @impl GenServer
      def handle_call({op, subscriber}, _from, server_state)
          when op in [:subscribe, :subscribe_snapshot] and subscriber == self() do
        {:reply, {:error, :reentrant_subscribe}, server_state}
      end

      def handle_call({op, subscriber, _}, _from, server_state)
          when op in [:subscribe_with, :subscribe_dependency] and subscriber == self() do
        {:reply, {:error, :reentrant_subscribe}, server_state}
      end

      def handle_call({op, {subscriber, _ref}, _}, _from, server_state)
          when op in [:subscribe_dependency, :monitor_dependency] and subscriber == self() do
        {:reply, {:error, :reentrant_subscribe}, server_state}
      end

      # Public reads must not pass a deferred event. Never hold a handshake
      # from the coordinator: it may be the process restoring these inputs.
      def handle_call({op, _} = request, {caller, _} = from, %{input_wait: _} = state)
          when op in [:subscribe, :subscribe_snapshot, :unsubscribe_external] and
                 caller != state.solve_app do
        Solve.Controller.__defer_input__(:handle_call, {request, from}, state)
      end

      def handle_call({:subscribe, subscriber}, _from, server_state) do
        Solve.Controller.__handle_subscribe__(subscriber, server_state)
      end

      def handle_call({:subscribe_snapshot, subscriber}, _from, server_state) do
        {:reply, _value, server_state} =
          Solve.Controller.__handle_subscribe__(subscriber, server_state)

        {:reply, Solve.Controller.__snapshot__(server_state), server_state}
      end

      def handle_call({:subscribe_dependency, subscriber, key}, _from, server_state) do
        Solve.Controller.__handle_dependency_subscribe__(subscriber, key, server_state)
      end

      def handle_call({:monitor_dependency, {pid, ref} = subscriber, key}, _from, server_state)
          when is_pid(pid) and is_reference(ref) do
        Solve.Controller.__handle_dependency_subscribe__(subscriber, key, server_state, :monitor)
      end

      @impl GenServer
      def handle_call({:subscribe_with, subscriber, encoder}, _from, server_state) do
        Solve.Controller.__handle_subscribe_with__(subscriber, encoder, server_state)
      end

      @impl GenServer
      def handle_call({:unsubscribe, subscription_ref}, _from, server_state) do
        Solve.Controller.__handle_unsubscribe__(subscription_ref, server_state)
      end

      def handle_call({:unsubscribe_external, subscriber}, _from, server_state) do
        Solve.Controller.__handle_external_unsubscribe__(subscriber, server_state)
      end

      @impl GenServer
      def handle_cast({:confirm_dependency, target, ref}, server_state) do
        Solve.Controller.__confirm_dependency__(target, ref, server_state)
      end

      def handle_cast({:restore_inputs, _, _, _, _, _, _} = restore, server_state) do
        Solve.Controller.__restore_inputs__(restore, server_state)
      end

      def handle_cast({:update_callbacks, _} = msg, %{input_wait: _} = server_state) do
        Solve.Controller.__defer_input__(:handle_cast, msg, server_state)
      end

      def handle_cast({:update_callbacks, callbacks}, server_state) do
        Solve.Controller.__handle_callbacks_update__(callbacks, server_state)
      end

      @impl GenServer
      def handle_cast({:event, _, _} = msg, %{input_guard: _} = server_state) do
        Solve.Controller.__guarded__(
          :handle_cast,
          msg,
          server_state,
          __solve_local_callbacks__(),
          nil
        )
      end

      def handle_cast({:event, event, payload}, server_state) do
        Solve.Controller.__handle_event__(event, payload, server_state)
      end

      def handle_info(_message, state), do: state

      defoverridable expose: 3, deps_changed: 3, handle_info: 2
      @on_definition Solve.Controller
      @on_definition Solve.DependencyUsage
    end
  end

  @doc false
  def __on_definition__(env, _kind, :handle_info, args, _guards, _body) do
    Module.put_attribute(env.module, :solve_controller_user_handle_info_arities, length(args))
  end

  def __on_definition__(env, :def, :deps_changed, [_, _, _], _guards, _body) do
    Module.put_attribute(env.module, :solve_controller_user_deps_changed, true)
  end

  def __on_definition__(_env, _kind, _name, _args, _guards, _body), do: :ok

  defmacro __before_compile__(env) do
    events = Module.get_attribute(env.module, :solve_controller_events, [])
    event_arities = resolve_event_arities!(events, env)
    handle_info_arity = resolve_handle_info_arity!(env)
    local_callbacks = Solve.DependencyUsage.compile(env, event_arities, handle_info_arity)

    quote do
      unquote(local_callbacks)
      @solve_controller_handle_info_arity unquote(handle_info_arity)

      def __solve_event_arities__, do: unquote(Macro.escape(event_arities))

      if unquote(events == []) do
        def __solve_event_arity__(event) when is_atom(event),
          do: raise(KeyError, key: event, term: %{})
      else
        def __solve_event_arity__(event) when is_atom(event),
          do: Map.fetch!(__solve_event_arities__(), event)
      end

      def __solve_handle_info_arity__, do: @solve_controller_handle_info_arity
      # Persisted metadata also includes definitions injected by later before_compile hooks.
      # This capability is resolved once at initialization, never on the update path.
      def __solve_deps_changed__,
        do: __MODULE__.__info__(:attributes)[:solve_controller_user_deps_changed] == [true]

      defoverridable handle_info: 2

      @impl GenServer
      def handle_info(message, %{input_guard: _} = server_state) do
        Solve.Controller.__guarded__(
          :handle_info,
          message,
          server_state,
          __solve_local_callbacks__(),
          fn ->
            super(message, server_state.state)
          end
        )
      end

      def handle_info(message, server_state) do
        Solve.Controller.__handle_info__(message, server_state, fn ->
          super(message, server_state.state)
        end)
      end
    end
  end

  defp resolve_event_arities!([], _env), do: %{}

  defp resolve_event_arities!(events, env) do
    definitions =
      env.module |> Module.definitions_in() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    arities = Map.new(events, fn event -> {event, Enum.sort(Map.get(definitions, event, []))} end)
    validate_event_arities!(arities, env)
    Map.new(arities, fn {event, [arity]} -> {event, arity} end)
  end

  defp validate_event_arities!(event_arities, env) do
    invalid_callbacks =
      event_arities
      |> Enum.filter(fn {_event, arities} ->
        not valid_event_arities?(arities) and length(arities) <= 1
      end)

    if invalid_callbacks != [] do
      callbacks = Enum.map_join(invalid_callbacks, ", ", &format_invalid_event_callback/1)

      raise CompileError,
        file: env.file,
        line: 1,
        description:
          "#{inspect(env.module)} must define declared event callback(s) with exactly one arity between /1 and /5: #{callbacks}"
    end

    duplicate_callbacks =
      event_arities
      |> Enum.filter(fn {_event, arities} -> length(arities) > 1 end)

    if duplicate_callbacks != [] do
      callbacks = Enum.map_join(duplicate_callbacks, "; ", &format_duplicate_event_callback/1)

      raise CompileError,
        file: env.file,
        line: 1,
        description:
          "#{inspect(env.module)} must not define declared event callback(s) at multiple arities: #{callbacks}"
    end
  end

  defp resolve_handle_info_arity!(env) do
    arities =
      env.module
      |> Module.get_attribute(:solve_controller_user_handle_info_arities, [])
      |> Enum.uniq()
      |> Enum.sort()

    validate_handle_info_arities!(arities, env)
    List.first(arities)
  end

  defp validate_handle_info_arities!(handle_info_arities, env) do
    invalid_handle_info_arities = Enum.reject(handle_info_arities, &valid_handle_info_arity?/1)

    if invalid_handle_info_arities != [] do
      callbacks = Enum.map_join(invalid_handle_info_arities, ", ", &format_handle_info_callback/1)

      raise CompileError,
        file: env.file,
        line: 1,
        description:
          "#{inspect(env.module)} must define handle_info callback(s) with exactly one arity between /2 and /5: #{callbacks}"
    end

    if length(handle_info_arities) > 1 do
      callbacks = Enum.map_join(handle_info_arities, ", ", &format_handle_info_callback/1)

      raise CompileError,
        file: env.file,
        line: 1,
        description:
          "#{inspect(env.module)} must not define handle_info callback(s) at multiple arities: #{callbacks}"
    end
  end

  @doc false
  def __handle_info__({:solve_event, event}, state, handlers) when is_atom(event),
    do: __handle_event__(event, %{}, state, handlers)

  def __handle_info__({:solve_event, event, payload}, state, handlers) when is_atom(event),
    do: __handle_event__(event, payload, state, handlers)

  def __handle_info__({:solve_event, event, argument, payload}, state, handlers)
      when is_atom(event),
      do: __handle_event__(event, {argument, payload}, state, handlers)

  def __handle_info__(
        %Solve.Message{type: :update, payload: %Update{} = update},
        state,
        _fallback
      ) do
    __handle_dependency_update__(update.app, update.controller_name, update.exposed_state, state)
  end

  def __handle_info__(%Solve.Message{}, state, _fallback), do: {:noreply, state}

  def __handle_info__(%DependencyUpdate{} = update, state, _fallback),
    do: __handle_dependency_update_message__(update, state)

  def __handle_info__({:DOWN, ref, :process, subscriber, _reason} = message, state, fallback)
      when is_reference(ref) and is_pid(subscriber) do
    if __subscriber_monitor_match__?(ref, subscriber, state),
      do: __handle_subscriber_down__(subscriber, state),
      else: fallback_info(message, state, fallback)
  end

  def __handle_info__(message, state, fallback), do: fallback_info(message, state, fallback)

  defp fallback_info(message, state, {local, fallback}) do
    case local.(:info) do
      {arity, fun} -> run_local(fun, arity, message, state)
      arity -> __handle_fallback_info__(message, state.module, arity, state, fallback)
    end
  end

  defp fallback_info(message, state, fallback) do
    __handle_fallback_info__(
      message,
      state.module,
      state.module.__solve_handle_info_arity__(),
      state,
      fallback
    )
  end

  @doc """
  Starts a controller GenServer.
  """
  @spec start_link(module(), keyword()) :: GenServer.on_start()
  def start_link(module, opts \\ []) when is_atom(module) and is_list(opts) do
    GenServer.start_link(module, opts, Keyword.take(opts, @genserver_start_options))
  end

  @doc """
  Subscribes a process to controller updates and returns the current exposed state.
  Returns `{:error, :reentrant_subscribe}` if the controller is the caller or subscriber.
  """
  @spec subscribe(GenServer.server(), pid()) :: map() | {:error, :reentrant_subscribe}
  def subscribe(controller, subscriber \\ self())

  def subscribe(controller, subscriber) when is_pid(subscriber) do
    subscription_call(controller, {:subscribe, subscriber})
  end

  def subscribe(_controller, subscriber) do
    raise ArgumentError, "subscribe/2 expects a pid subscriber, got: #{inspect(subscriber)}"
  end

  @doc false
  def subscribe_snapshot(controller, subscriber, timeout \\ 1_000) do
    subscription_call(controller, {:subscribe_snapshot, subscriber}, timeout)
  end

  @doc false
  # Runtime retries supply a stable ref. A bare PID requests a new stream.
  @spec subscribe_dependency(GenServer.server(), pid() | {pid(), reference()}, atom(), timeout()) ::
          {:ok, Update.t(), reference()} | :failed | {:error, :reentrant_subscribe}
  def subscribe_dependency(controller, subscriber, key, timeout \\ 1_000) do
    subscription_call(controller, {:subscribe_dependency, subscriber, key}, timeout)
  end

  @doc false
  @spec subscribe_with(GenServer.server(), pid(), dependency_encoder()) ::
          {:ok, map(), reference()} | {:error, :reentrant_subscribe}
  def subscribe_with(controller, subscriber, encoder)
      when is_pid(subscriber) and is_function(encoder, 1) do
    subscription_call(controller, {:subscribe_with, subscriber, encoder})
  end

  def subscribe_with(_controller, subscriber, _encoder) do
    raise ArgumentError,
          "subscribe_with/3 expects a pid subscriber and unary encoder, got: #{inspect(subscriber)}"
  end

  # A direct call to self (including by registered name) never reaches handle_call.
  defp subscription_call(controller, request, timeout \\ 5_000) do
    GenServer.call(controller, request, timeout)
  catch
    :exit, {:calling_self, {GenServer, :call, _}} -> {:error, :reentrant_subscribe}
  end

  @doc false
  @spec unsubscribe(GenServer.server(), reference()) :: :ok
  def unsubscribe(controller, subscription_ref) when is_reference(subscription_ref) do
    GenServer.call(controller, {:unsubscribe, subscription_ref})
  end

  def unsubscribe(_controller, subscription_ref) do
    raise ArgumentError,
          "unsubscribe/2 expects a subscription reference, got: #{inspect(subscription_ref)}"
  end

  @doc false
  # The runtime validates replies from custom controller implementations.
  @spec unsubscribe_external(GenServer.server(), pid(), timeout()) :: term()
  def unsubscribe_external(controller, subscriber, timeout \\ 1_000)

  def unsubscribe_external(controller, subscriber, timeout) when is_pid(subscriber) do
    GenServer.call(controller, {:unsubscribe_external, subscriber}, timeout)
  end

  def unsubscribe_external(_controller, subscriber, _timeout) do
    raise ArgumentError,
          "unsubscribe_external/3 expects a pid subscriber, got: #{inspect(subscriber)}"
  end

  @doc """
  Dispatches an event to a controller.
  """
  @spec dispatch(GenServer.server(), term(), term()) :: :ok
  def dispatch(controller, event, payload \\ %{}) do
    GenServer.cast(controller, {:event, event, payload})
  end

  @doc false
  @spec update_callbacks(GenServer.server(), callbacks() | nil) :: :ok
  def update_callbacks(controller, callbacks) do
    GenServer.cast(controller, {:update_callbacks, normalize_optional_map(callbacks)})
  end

  @doc false
  def __init__(module, opts, local \\ nil) when is_atom(module) and is_list(opts) do
    solve_app = Keyword.get(opts, :solve_app)
    controller_name = Keyword.get(opts, :controller_name, module)
    params = Keyword.get(opts, :params)
    guard = Keyword.get(opts, :input_guard)

    cond do
      params in [nil, false] ->
        {:stop, {:invalid_init_params, controller_name, params}}

      guard != nil and local.(:keys) != elem(guard, 1) ->
        # The controller changed while the supervisor was starting a batch.
        # Reject the seed before user code runs; this isn't a child failure.
        {:stop, {:solve_inputs_changed, elem(guard, 0)}}

      true ->
        dependencies = normalize_optional_map(Keyword.get(opts, :dependencies))
        callbacks = normalize_optional_map(Keyword.get(opts, :callbacks))

        {state, exposed, deps_changed?} =
          if guard do
            initial = local.(:init).(params, dependencies)
            {initial, initial, false}
          else
            initialize(module, params, dependencies, solve_app)
          end

        exposed_state = validate_exposed_state!(exposed, module, controller_name)

        server_state = %{
          module: module,
          solve_app: solve_app,
          controller_name: controller_name,
          state: state,
          params: params,
          dependencies: dependencies,
          callbacks: callbacks,
          exposed_state: exposed_state,
          generation: Keyword.get(opts, :generation),
          revision: 0,
          dependency_versions: Keyword.get(opts, :dependency_versions, %{}),
          collection_inputs: Keyword.get(opts, :collection_inputs, %{}),
          collection_repairs: %{},
          deps_changed?: deps_changed?,
          subscribers: %{},
          subscription_refs_by_pid: %{},
          subscriber_monitor_refs_by_pid: %{},
          external_subscription_refs_by_pid: %{}
        }

        if guard, do: {:ok, Map.put(server_state, :input_guard, guard)}, else: {:ok, server_state}
    end
  end

  defp initialize(module, params, dependencies, app) do
    hook? = module.__solve_deps_changed__()
    initial = module.init(params, dependencies)

    state =
      if hook?,
        do: run_deps_changed(module, initial, dependencies, params, app),
        else: initial

    {state, module.expose(state, dependencies, params), hook?}
  end

  # Match the contract in this handler's code version, not a module queried
  # just before an external call. No app request or metadata scan normally.
  @doc false
  def __guarded__(:handle_info, {:DOWN, ref, :process, pid, _}, state, _, _)
      when is_pid(pid) and is_reference(ref) and
             :erlang.map_get(pid, state.subscriber_monitor_refs_by_pid) == ref,
      do: __handle_subscriber_down__(pid, state)

  def __guarded__(kind, msg, %{input_guard: {_, keys}} = state, local, fallback) do
    if not is_map_key(state, :input_wait) and local.(:keys) == keys do
      case msg do
        {:event, event, payload} when kind == :handle_cast ->
          __handle_event__(event, payload, state, {local, fallback})

        _ ->
          __handle_info__(msg, state, {local, fallback})
      end
    else
      __defer_input__(kind, msg, state)
    end
  end

  # Never call the coordinator synchronously from a controller. In particular,
  # it may be waiting on this child's own subscription handshake.
  @doc false
  def __defer_input__(kind, msg, %{input_wait: wait} = state),
    do: {:noreply, %{state | input_wait: [{kind, msg} | wait]}}

  def __defer_input__(kind, msg, %{input_guard: {token, _}} = state) do
    send(
      state.solve_app,
      {:restore_inputs, state.controller_name, self(), state.generation, token}
    )

    {:noreply, Map.put(state, :input_wait, [{kind, msg}])}
  end

  @doc false
  def __restore_inputs__(
        {:restore_inputs, app, generation, guard, values, versions, inputs},
        %{solve_app: app, generation: generation, input_guard: guard} = state
      ) do
    {wait, state} = Map.pop(state, :input_wait, [])
    state = Map.delete(state, :input_guard)
    # This is the previous accepted view, not a publication. Live fields
    # may already be ahead. Only ordinary updates should run user hooks.
    state = %{
      state
      | dependencies: Map.merge(values, state.dependencies),
        dependency_versions: Map.merge(versions, state.dependency_versions),
        collection_inputs: inputs,
        deps_changed?: state.module.__solve_deps_changed__()
    }

    # Replay through the current module, never a closure over old code.
    Enum.reduce(Enum.reverse(wait), {:noreply, state}, fn
      {:handle_call, {request, from}}, {:noreply, acc} ->
        {:reply, reply, next} = acc.module.handle_call(request, from, acc)
        GenServer.reply(from, reply)
        {:noreply, next}

      {kind, message}, {:noreply, acc} ->
        apply(acc.module, kind, [message, acc])
    end)
  end

  def __restore_inputs__(_, state), do: {:noreply, state}

  @doc false
  def __snapshot__(server_state) do
    %Update{
      app: server_state.solve_app,
      controller_name: server_state.controller_name,
      exposed_state: server_state.exposed_state,
      version: if(server_state.generation, do: {server_state.generation, server_state.revision}),
      pid: self(),
      events: server_state.module.__events__()
    }
  end

  @doc false
  def __handle_dependency_subscribe__(subscriber, key, server_state, kind \\ :dependency)

  def __handle_dependency_subscribe__(subscriber, key, server_state, kind)
      when is_pid(subscriber) do
    __handle_dependency_subscribe__({subscriber, make_ref()}, key, server_state, kind)
  end

  def __handle_dependency_subscribe__({subscriber, ref}, key, server_state, kind)
      when is_pid(subscriber) and is_reference(ref) do
    case Map.get(server_state.subscribers, ref) do
      nil ->
        state = put_subscription(server_state, ref, subscriber, {kind, key})
        {:reply, {:ok, dependency_snapshot(state, kind), ref}, state}

      %{subscriber: ^subscriber, kind: {^kind, ^key}} ->
        {:reply, {:ok, dependency_snapshot(server_state, kind), ref}, server_state}

      _other_subscription ->
        {:reply, :failed, server_state}
    end
  end

  # Keep the same attachment and monitor lifetime, but never copy the
  # catalog into an acknowledgement, including late confirmations.
  defp dependency_snapshot(state, :monitor), do: %{__snapshot__(state) | exposed_state: nil}
  defp dependency_snapshot(state, :dependency), do: __snapshot__(state)

  @doc false
  def __confirm_dependency__(target, ref, state) do
    case state.subscribers[ref] do
      %{subscriber: subscriber, kind: {kind, key}}
      when kind in [:monitor, :dependency] and is_pid(state.solve_app) ->
        send(
          state.solve_app,
          {:dependency_attached, target, subscriber, key, ref, dependency_snapshot(state, kind)}
        )

      _ ->
        :ok
    end

    {:noreply, state}
  end

  @doc false
  def __handle_subscribe__(
        subscriber,
        %{exposed_state: exposed_state, external_subscription_refs_by_pid: external_refs} =
          server_state
      )
      when is_pid(subscriber) do
    server_state =
      if Map.has_key?(external_refs, subscriber) do
        server_state
      else
        subscription_ref = make_ref()

        put_subscription(
          server_state,
          subscription_ref,
          subscriber,
          {:external, server_state.solve_app, server_state.controller_name}
        )
        |> put_in([:external_subscription_refs_by_pid, subscriber], subscription_ref)
      end

    {:reply, exposed_state, server_state}
  end

  @doc false
  def __handle_subscribe_with__(
        subscriber,
        encoder,
        %{exposed_state: exposed_state} = server_state
      )
      when is_pid(subscriber) and is_function(encoder, 1) do
    subscription_ref = make_ref()

    server_state =
      put_subscription(server_state, subscription_ref, subscriber, {:internal, encoder})

    {:reply, {:ok, exposed_state, subscription_ref}, server_state}
  end

  @doc false
  def __handle_unsubscribe__(subscription_ref, server_state)
      when is_reference(subscription_ref) do
    {:reply, :ok, delete_subscription(server_state, subscription_ref)}
  end

  @doc false
  def __handle_external_unsubscribe__(subscriber, server_state) when is_pid(subscriber) do
    case Map.get(server_state.external_subscription_refs_by_pid, subscriber) do
      nil -> {:reply, :ok, server_state}
      ref -> {:reply, :ok, delete_subscription(server_state, ref)}
    end
  end

  @doc false
  def __handle_callbacks_update__(callbacks, server_state) when is_map(callbacks) do
    {:noreply, %{server_state | callbacks: callbacks}}
  end

  @doc false
  def __handle_event__(event, payload, state, handlers \\ nil)

  def __handle_event__(event, payload, state, {local, _}) do
    case local.({:event, event}) do
      {arity, fun} -> run_local(fun, arity, payload, state)
      nil -> undeclared_event(event, state)
    end
  end

  def __handle_event__(event, payload, %{module: module} = state, _) do
    if arity = Map.get(module.__solve_event_arities__(), event) do
      next =
        with_solve_app(state.solve_app, fn ->
          apply(module, event, event_args(arity, payload, state))
        end)

      {:noreply, refresh_exposed_state(%{state | state: next})}
    else
      undeclared_event(event, state)
    end
  end

  defp run_local(fun, arity, payload, state) do
    next =
      with_solve_app(state.solve_app, fn -> apply(fun, event_args(arity, payload, state)) end)

    {:noreply, refresh_exposed_state(%{state | state: next})}
  end

  defp undeclared_event(event, state) do
    Logger.warning(
      "discarding undeclared Solve controller event #{inspect(event)} for #{inspect(state.controller_name)}"
    )

    {:noreply, state}
  end

  @doc false
  def __handle_dependency_update__(
        solve_app,
        dependency_name,
        exposed_state,
        %{solve_app: solve_app} = server_state
      ) do
    __handle_dependency_update_message__(
      DependencyUpdate.replace(solve_app, dependency_name, exposed_state),
      server_state
    )
  end

  def __handle_dependency_update__(_solve_app, _dependency_name, _exposed_state, server_state) do
    {:noreply, server_state}
  end

  @doc false
  def __handle_dependency_update_message__(
        %DependencyUpdate{app: app, op: op} = update,
        %{solve_app: app} = state
      )
      when is_tuple(op) do
    case CollectionDelivery.prepare(update, state) do
      {:ok, normalized, state} -> accept_dependency_update(normalized, state)
      {:ignore, state} -> {:noreply, state}
    end
  end

  def __handle_dependency_update_message__(
        %DependencyUpdate{app: app} = update,
        %{solve_app: app} = state
      ),
      do: accept_dependency_update(update, state)

  def __handle_dependency_update_message__(%DependencyUpdate{}, state), do: {:noreply, state}

  defp accept_dependency_update(dependency_update, server_state) do
    previous = Map.get(server_state.dependency_versions, dependency_update.key)

    if (server_state.generation == nil or dependency_update.version != nil) and
         Update.newer?(dependency_update.version, previous) do
      server_state =
        if dependency_update.op == :replace and
             is_map_key(server_state.collection_repairs, dependency_update.key),
           do: CollectionDelivery.clear(server_state, dependency_update.key),
           else: server_state

      server_state =
        server_state
        |> apply_versioned_dependency_update(dependency_update)
        |> refresh_exposed_state()

      {:noreply, server_state}
    else
      {:noreply, server_state}
    end
  end

  @doc false
  def __handle_subscriber_down__(
        subscriber,
        %{subscriber_monitor_refs_by_pid: monitor_refs} = server_state
      ) do
    server_state =
      if Map.has_key?(monitor_refs, subscriber) do
        remove_subscriber(server_state, subscriber)
      else
        server_state
      end

    {:noreply, server_state}
  end

  @doc false
  def __subscriber_monitor_match__?(ref, subscriber, %{
        subscriber_monitor_refs_by_pid: monitor_refs
      })
      when is_reference(ref) and is_pid(subscriber) do
    Map.get(monitor_refs, subscriber) == ref
  end

  @doc false
  def __handle_fallback_info__(_message, _module, nil, server_state, _super_handle_info) do
    {:noreply, server_state}
  end

  def __handle_fallback_info__(
        _message,
        _module,
        2,
        %{solve_app: solve_app} = server_state,
        super_handle_info
      )
      when is_function(super_handle_info, 0) do
    new_state = with_solve_app(solve_app, super_handle_info)
    {:noreply, refresh_exposed_state(%{server_state | state: new_state})}
  end

  def __handle_fallback_info__(
        message,
        module,
        handle_info_arity,
        %{solve_app: solve_app} = server_state,
        _super_handle_info
      )
      when handle_info_arity in 3..5 do
    new_state =
      with_solve_app(solve_app, fn ->
        apply(module, :handle_info, event_args(handle_info_arity, message, server_state))
      end)

    {:noreply, refresh_exposed_state(%{server_state | state: new_state})}
  end

  defp validate_events_option!(opts, caller) when is_list(opts) do
    opts
    |> Keyword.get(:events, [])
    |> validate_events!(caller)
  end

  defp validate_events_option!(opts, caller) do
    raise CompileError,
      file: caller.file,
      line: caller.line,
      description: "use Solve.Controller expects a keyword list, got: #{inspect(opts)}"
  end

  defp validate_events!(events, caller) when is_list(events) do
    cond do
      not Enum.all?(events, &is_atom/1) ->
        raise CompileError,
          file: caller.file,
          line: caller.line,
          description:
            "Solve.Controller events must be a list of unique atoms, got: #{inspect(events)}"

      length(events) != MapSet.size(MapSet.new(events)) ->
        raise CompileError,
          file: caller.file,
          line: caller.line,
          description:
            "Solve.Controller events must be a list of unique atoms, got: #{inspect(events)}"

      :deps_changed in events ->
        raise CompileError,
          file: caller.file,
          line: caller.line,
          description: ":deps_changed is reserved for the deps_changed/3 lifecycle callback"

      true ->
        events
    end
  end

  defp validate_events!(events, caller) do
    raise CompileError,
      file: caller.file,
      line: caller.line,
      description:
        "Solve.Controller events must be a list of unique atoms, got: #{inspect(events)}"
  end

  defp normalize_optional_map(nil), do: %{}
  defp normalize_optional_map(value), do: value

  defp valid_event_arities?([arity]) when arity in 1..5, do: true
  defp valid_event_arities?(_arities), do: false

  defp valid_handle_info_arity?(arity) when arity in 2..5, do: true
  defp valid_handle_info_arity?(_arity), do: false

  defp format_invalid_event_callback({event, []}), do: Atom.to_string(event)
  defp format_invalid_event_callback({event, [arity]}), do: "#{event}/#{arity}"

  defp format_duplicate_event_callback({event, arities}) do
    arities
    |> Enum.map_join(", ", fn arity -> "#{event}/#{arity}" end)
    |> then(&"#{event} (#{&1})")
  end

  defp format_handle_info_callback(arity), do: "handle_info/#{arity}"

  defp event_args(1, payload, _server), do: [payload]
  defp event_args(2, payload, server), do: [payload, server.state]
  defp event_args(3, payload, server), do: [payload, server.state, server.dependencies]

  defp event_args(4, payload, server),
    do: [payload, server.state, server.dependencies, server.callbacks]

  defp event_args(5, payload, server),
    do: [payload, server.state, server.dependencies, server.callbacks, server.params]

  defp with_solve_app(solve_app, fun) when is_function(fun, 0) do
    missing_app = make_ref()
    previous_app = Process.get(:solve_app, missing_app)
    Process.put(:solve_app, solve_app)

    try do
      fun.()
    after
      restore_solve_app(previous_app, missing_app)
    end
  end

  defp restore_solve_app(previous_app, missing_app) when previous_app == missing_app do
    Process.delete(:solve_app)
  end

  defp restore_solve_app(app, _missing_app) do
    Process.put(:solve_app, app)
  end

  defp apply_versioned_dependency_update(%{deps_changed?: false} = server_state, update) do
    server_state = apply_dependency_update(update, server_state)
    put_in(server_state.dependency_versions[update.key], update.version)
  end

  defp apply_versioned_dependency_update(server_state, update) do
    previous = Map.fetch(server_state.dependencies, update.key)
    server_state = apply_dependency_update(update, server_state)
    server_state = put_in(server_state.dependency_versions[update.key], update.version)

    if binding_changed?(previous, update, server_state.dependencies) do
      state =
        run_deps_changed(
          server_state.module,
          server_state.state,
          server_state.dependencies,
          server_state.params,
          server_state.solve_app
        )

      %{server_state | state: state}
    else
      server_state
    end
  end

  # A put cannot reorder existing IDs or touch any other row. Avoid comparing
  # the whole collection when deciding whether to run a stateful hook.
  defp binding_changed?(
         {:ok, %Collection{items: items}},
         %{op: :collection_put, id: id, value: value},
         _
       ),
       do: Map.fetch(items, id) !== {:ok, value}

  defp binding_changed?(previous, update, dependencies),
    do: previous !== Map.fetch(dependencies, update.key)

  defp run_deps_changed(module, state, dependencies, params, solve_app) do
    with_solve_app(solve_app, fn -> module.deps_changed(state, dependencies, params) end)
  end

  defp apply_dependency_update(
         %DependencyUpdate{key: key, op: :replace, value: value},
         %{dependencies: dependencies} = server_state
       ) do
    %{server_state | dependencies: Map.put(dependencies, key, value)}
  end

  defp apply_dependency_update(
         %DependencyUpdate{key: key, op: :collection_put, id: id, value: value},
         %{dependencies: dependencies} = server_state
       ) do
    collection = dependencies |> Map.get(key, Collection.empty()) |> ensure_collection!(key)

    %{
      server_state
      | dependencies: Map.put(dependencies, key, Collection.put(collection, id, value))
    }
  end

  defp apply_dependency_update(
         %DependencyUpdate{key: key, op: :collection_delete, id: id},
         %{dependencies: dependencies} = server_state
       ) do
    collection = dependencies |> Map.get(key, Collection.empty()) |> ensure_collection!(key)
    %{server_state | dependencies: Map.put(dependencies, key, Collection.delete(collection, id))}
  end

  defp apply_dependency_update(
         %DependencyUpdate{key: key, op: :collection_reorder, ids: ids},
         %{dependencies: dependencies} = server_state
       ) do
    collection = dependencies |> Map.get(key, Collection.empty()) |> ensure_collection!(key)

    %{
      server_state
      | dependencies: Map.put(dependencies, key, Collection.reorder(collection, ids))
    }
  end

  defp put_subscription(server_state, subscription_ref, subscriber, kind) do
    {monitors, refs} =
      SubscriberIndex.put(
        server_state.subscriber_monitor_refs_by_pid,
        server_state.subscription_refs_by_pid,
        subscriber,
        subscription_ref
      )

    entry = %{subscriber: subscriber, kind: kind}

    %{
      server_state
      | subscribers: Map.put(server_state.subscribers, subscription_ref, entry),
        subscriber_monitor_refs_by_pid: monitors,
        subscription_refs_by_pid: refs
    }
  end

  defp delete_subscription(%{subscribers: subscribers} = server_state, subscription_ref) do
    case Map.pop(subscribers, subscription_ref) do
      {nil, _subscribers} ->
        server_state

      {%{subscriber: subscriber}, subscribers} ->
        external_refs =
          case Map.get(server_state.external_subscription_refs_by_pid, subscriber) do
            ^subscription_ref ->
              Map.delete(server_state.external_subscription_refs_by_pid, subscriber)

            _ ->
              server_state.external_subscription_refs_by_pid
          end

        {monitors, refs} =
          SubscriberIndex.delete(
            server_state.subscriber_monitor_refs_by_pid,
            server_state.subscription_refs_by_pid,
            subscriber,
            subscription_ref
          )

        %{
          server_state
          | subscribers: subscribers,
            subscriber_monitor_refs_by_pid: monitors,
            subscription_refs_by_pid: refs,
            external_subscription_refs_by_pid: external_refs
        }
    end
  end

  defp remove_subscriber(state, subscriber) do
    {owned, monitors, refs} =
      SubscriberIndex.pop_down(
        state.subscriber_monitor_refs_by_pid,
        state.subscription_refs_by_pid,
        subscriber
      )

    %{
      state
      | subscribers: Map.drop(state.subscribers, owned),
        subscriber_monitor_refs_by_pid: monitors,
        subscription_refs_by_pid: refs,
        external_subscription_refs_by_pid:
          Map.delete(state.external_subscription_refs_by_pid, subscriber)
    }
  end

  # The proof requires the default exposure. Don't call a newly loaded
  # override with the narrow inputs of an already executing callback.
  defp refresh_exposed_state(%{input_guard: _} = state) do
    exposed = validate_exposed_state!(state.state, state.module, state.controller_name)
    maybe_broadcast_update(state, exposed)
  end

  defp refresh_exposed_state(server_state) do
    new_exposed_state =
      server_state.module.expose(
        server_state.state,
        server_state.dependencies,
        server_state.params
      )
      |> validate_exposed_state!(server_state.module, server_state.controller_name)

    maybe_broadcast_update(server_state, new_exposed_state)
  end

  defp maybe_broadcast_update(server_state, new_exposed_state) do
    if server_state.exposed_state === new_exposed_state do
      server_state
    else
      server_state = %{
        server_state
        | exposed_state: new_exposed_state,
          revision: server_state.revision + 1
      }

      broadcast_update(server_state, new_exposed_state)
      server_state
    end
  end

  defp broadcast_update(server_state, new_exposed_state) do
    external_message =
      if map_size(server_state.external_subscription_refs_by_pid) > 0,
        do: Update.message(__snapshot__(server_state))

    version = if server_state.generation, do: {server_state.generation, server_state.revision}

    Enum.each(server_state.subscribers, fn {_subscription_ref, entry} ->
      case build_subscriber_message(
             entry,
             server_state,
             new_exposed_state,
             external_message,
             version
           ) do
        nil -> :ok
        message -> send(entry.subscriber, message)
      end
    end)
  end

  defp build_subscriber_message(
         %{kind: {:external, _solve_app, _controller_name}},
         _server_state,
         _new_exposed_state,
         external_message,
         _version
       ) do
    external_message
  end

  defp build_subscriber_message(%{kind: {:monitor, _}}, _, _, _, _), do: nil

  defp build_subscriber_message(
         %{kind: {:dependency, key}},
         server_state,
         new_exposed_state,
         _external_message,
         version
       ) do
    DependencyUpdate.replace(
      server_state.solve_app,
      key,
      new_exposed_state,
      version
    )
  end

  defp build_subscriber_message(
         %{kind: {:internal, encoder}},
         _server_state,
         new_exposed_state,
         _external_message,
         _version
       ) do
    encoder.(new_exposed_state)
  end

  defp ensure_collection!(%Collection{} = collection, _key), do: collection
  defp ensure_collection!(nil, _key), do: Collection.empty()

  defp ensure_collection!(value, key) do
    raise ArgumentError,
          "Solve dependency #{inspect(key)} expected a Solve.Collection, got: #{inspect(value)}"
  end

  defp validate_exposed_state!(exposed_state, _module, _controller_name)
       when is_map(exposed_state) and not is_struct(exposed_state) do
    exposed_state
  end

  defp validate_exposed_state!(exposed_state, module, controller_name) do
    raise ArgumentError,
          "#{inspect(module)} expose/3 for #{inspect(controller_name)} must return a plain map, got: #{inspect(exposed_state)}"
  end
end
