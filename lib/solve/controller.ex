defmodule Solve.Controller do
  @moduledoc """
  In Solve your main building block is the controller. Controllers are composed in the
  app state graph, and they can depend on each other. UI can subscribe to the controller
  state. Each controller has its own internal state, and each controller has read access
  to the exposed state of its dependencies.

  Controllers run in independent `GenServer` processes. Implement the Solve
  callbacks below. The app does not call a controller's custom `start_link/1`.
  GenServer lifecycle overrides are not part of the controller API.

  ## Responsibilities

  - Manage internal user state
  - Handle UI events
  - Refresh cached dependency state when dependencies change
  - Publish changes to the exposed state

  ## Subscriptions

  Use `Solve.subscribe/2` or `Solve.Lookup` with a controller name or a
  `{collection, id}` target. The manager tracks interest across worker
  lifetimes. Workers publish directly, but cannot be subscribed to by PID.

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

  ## Params and Callbacks

  In a graph, `nil` and `false` params keep the controller off. Any truthy
  value starts it. Equal params (`==`) retain its state. A standalone start
  with falsy params fails with `{:invalid_init_params, controller_name, value}`.

  `callbacks` is a map available to event handlers and Solve-style `handle_info`.
  Event handlers can have arity `1` through `5`. Solve passes the leading
  runtime inputs the handler asks for:

      event_name(event_payload)
      event_name(event_payload, state)
      event_name(event_payload, state, dependencies)
      event_name(event_payload, state, dependencies, callbacks)
      event_name(event_payload, state, dependencies, callbacks, init_params)

  Declaring the same event at multiple arities is a compile error.

  Senders can append a runtime payload to an event binding returned by
  `Solve.Lookup.event/2` or `Solve.Lookup.event/3`. With no fixed argument, the
  handler receives the runtime payload. With both a fixed argument and a runtime
  payload, it receives `{argument, payload}` as its first input; the remaining
  inputs (state, dependencies, callbacks and init params) are unchanged. Without
  an appended payload, a fixed argument is delivered unchanged.

  ## Messages and dispatch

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
  alias Solve.DependencyUpdate
  alias Solve.Update

  @genserver_start_options [:name, :timeout, :debug, :spawn_opt, :hibernate_after]

  @type state :: any()
  @type dependencies :: %{optional(atom()) => map() | Collection.t(map()) | nil}
  @type callbacks :: map()
  @type init_params :: any()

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
      def init(opts), do: Solve.Controller.__init__(__MODULE__, opts)

      # Reject obsolete calls without letting an old client crash a worker.
      @impl GenServer
      def handle_call(_request, _from, state), do: {:reply, {:error, :unsupported_call}, state}

      @impl GenServer
      def handle_cast({:update_callbacks, callbacks}, server_state) do
        Solve.Controller.__handle_callbacks_update__(callbacks, server_state)
      end

      @impl GenServer
      def handle_cast({:event, event, payload}, server_state) do
        Solve.Controller.__handle_event__(event, payload, server_state)
      end

      def handle_info(_message, state), do: state

      defoverridable expose: 3, deps_changed: 3, handle_call: 3, handle_info: 2
      @on_definition Solve.Controller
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
    events = Module.get_attribute(env.module, :solve_controller_events) || []

    handle_info_arities =
      env.module
      |> Module.get_attribute(:solve_controller_user_handle_info_arities)
      |> Kernel.||([])
      |> Enum.uniq()
      |> Enum.sort()

    event_arities = resolve_event_arities!(events, env)
    validate_handle_info_arities!(handle_info_arities, env)
    handle_info_arity = List.first(handle_info_arities)

    quote do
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
  def __handle_info__({:solve_event, event}, state, _fallback) when is_atom(event),
    do: __handle_direct_event__(event, %{}, state)

  def __handle_info__({:solve_event, event, payload}, state, _fallback) when is_atom(event),
    do: __handle_direct_event__(event, payload, state)

  def __handle_info__({:solve_event, event, argument, payload}, state, _fallback)
      when is_atom(event),
      do: __handle_direct_event__(event, {argument, payload}, state)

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

  def __handle_info__(message, state, fallback) do
    __handle_fallback_info__(
      message,
      state.module,
      state.module.__solve_handle_info_arity__(),
      state,
      fallback
    )
  end

  @doc """
  Starts a standalone controller with truthy `:params`. Standalone controllers
  have no subscription API. Declare a controller in a Solve app for managed
  subscriptions and lifecycle.
  """
  @spec start_link(module(), keyword()) :: GenServer.on_start()
  def start_link(module, opts \\ []) when is_atom(module) and is_list(opts) do
    GenServer.start_link(module, opts, Keyword.take(opts, @genserver_start_options))
  end

  @doc """
  Dispatches an event to a specific controller instance. An event sent to a
  PID does not follow a replacement. For app targets use `Solve.dispatch/4`.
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
  def __init__(module, opts) when is_atom(module) and is_list(opts) do
    solve_app = Keyword.get(opts, :solve_app)
    controller_name = Keyword.get(opts, :controller_name, module)
    params = Keyword.get(opts, :params)

    if params in [nil, false] do
      {:stop, {:invalid_init_params, controller_name, params}}
    else
      dependencies = normalize_optional_map(Keyword.get(opts, :dependencies))
      callbacks = normalize_optional_map(Keyword.get(opts, :callbacks))
      deps_changed? = module.__solve_deps_changed__()
      state = module.init(params, dependencies)

      state =
        if deps_changed?,
          do: run_deps_changed(module, state, dependencies, params, solve_app),
          else: state

      exposed_state =
        validate_exposed_state!(
          module.expose(state, dependencies, params),
          module,
          controller_name
        )

      {:ok,
       %{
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
         deps_changed?: deps_changed?
       }}
    end
  end

  @doc false
  def __handle_callbacks_update__(callbacks, server_state) when is_map(callbacks) do
    {:noreply, %{server_state | callbacks: callbacks}}
  end

  @doc false
  def __handle_direct_event__(event, payload, server_state) when is_atom(event) do
    __handle_event__(event, payload, server_state)
  end

  @doc false
  def __handle_event__(
        event,
        payload,
        %{module: module, controller_name: controller_name, solve_app: solve_app} = server_state
      ) do
    if arity = Map.get(module.__solve_event_arities__(), event) do
      new_state =
        with_solve_app(solve_app, fn ->
          apply(module, event, event_args(arity, payload, server_state))
        end)

      server_state = %{server_state | state: new_state}
      {:noreply, refresh_exposed_state(server_state)}
    else
      Logger.warning(
        "discarding undeclared Solve controller event #{inspect(event)} for #{inspect(controller_name)}"
      )

      {:noreply, server_state}
    end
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
  def __handle_dependency_replace__(key, version, value, server_state) do
    if newer_dependency?(server_state, key, version) do
      commit_dependency(server_state, key, version, value)
    else
      {:noreply, server_state}
    end
  end

  @doc false
  def __handle_dependency_update_message__(
        %DependencyUpdate{app: solve_app, key: key, version: version} = update,
        %{solve_app: solve_app} = server_state
      ) do
    if newer_dependency?(server_state, key, version) do
      value = dependency_value(update, server_state.dependencies)
      commit_dependency(server_state, key, version, value)
    else
      {:noreply, server_state}
    end
  end

  def __handle_dependency_update_message__(%DependencyUpdate{}, server_state) do
    {:noreply, server_state}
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

  defp newer_dependency?(s, key, version) do
    (s.generation == nil or version != nil) and
      Update.newer?(version, Map.get(s.dependency_versions, key))
  end

  # Equal values still advance the fence and refresh exposure. A missing
  # binding differs from an existing binding whose value is nil.
  defp commit_dependency(s, key, version, value) do
    deps = Map.put(s.dependencies, key, value)
    versions = Map.put(s.dependency_versions, key, version)

    state =
      if s.deps_changed? and Map.fetch(s.dependencies, key) !== {:ok, value} do
        run_deps_changed(s.module, s.state, deps, s.params, s.solve_app)
      else
        s.state
      end

    next = %{s | state: state, dependencies: deps, dependency_versions: versions}
    {:noreply, refresh_exposed_state(next)}
  end

  defp run_deps_changed(module, state, dependencies, params, solve_app) do
    with_solve_app(solve_app, fn -> module.deps_changed(state, dependencies, params) end)
  end

  defp dependency_value(%DependencyUpdate{op: :replace, value: value}, _), do: value

  defp dependency_value(%DependencyUpdate{key: key} = update, dependencies) do
    collection = dependencies |> Map.get(key, Collection.empty()) |> ensure_collection!(key)

    case update.op do
      :collection_put -> Collection.put(collection, update.id, update.value)
      :collection_delete -> Collection.delete(collection, update.id)
      :collection_reorder -> Collection.reorder(collection, update.ids)
    end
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

      if is_map_key(server_state, :graph_token), do: Solve.Runtime.Stream.publish(server_state)
      server_state
    end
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
