defmodule Solve.DependencyUsage do
  @moduledoc false

  # Only the generated server may see the outer GenServer state. Track extra
  # clauses as well as overrides: the first clause's metadata cannot tell us
  # whether a user appended another one.
  @raw_callbacks [
    :start_link,
    :handle_call,
    :handle_cast,
    :handle_continue,
    :terminate,
    :code_change,
    :format_status
  ]

  def register(module) do
    Module.register_attribute(module, :solve_dependency_usage, persist: true)
    if Module.definitions_in(module) != [], do: opaque(module)
  end

  defp opaque(module), do: Module.put_attribute(module, :solve_dependency_usage, :unknown)

  def __on_definition__(env, :def, name, args, _, _)
      when name in @raw_callbacks or (name == :init and length(args) == 1),
      do: opaque(env.module)

  def __on_definition__(env, :def, name, [_, _, _], _, _)
      when name in [:expose, :deps_changed] do
    # Even a hook ignoring its input can count updates or change exposure.
    Module.put_attribute(env.module, :solve_observes_updates, true)
  end

  def __on_definition__(_, _, _, _, _, _), do: :ok

  def compile(%Macro.Env{module: module} = env, events, info) do
    # Accumulating attributes are returned newest first. A later hook can
    # replace any definition after analysis, including a generated handler.
    with [{Solve.Controller, :__before_compile__} | _] <-
           Module.get_attribute(module, :before_compile),
         nil <- Module.get_attribute(module, :solve_dependency_usage) do
      keys =
        if Module.get_attribute(module, :solve_observes_updates),
          do: :all,
          else: inputs(env, events, info)

      Module.put_attribute(module, :solve_dependency_usage, {:v2, keys})
      local_callbacks(keys, events, info)
    else
      _ ->
        opaque(module)
        local_callbacks(:unknown, events, info)
    end
  end

  # A check followed by apply(module, ...) could cross a code load. Instead
  # the proof and local captures come from the very same module version.
  # The captures live for one message only, never in the app or child state.
  defp local_callbacks(keys, events, info) when is_list(keys) do
    # Keep the generated function outside the event arity range (1..5).
    handlers =
      Enum.flat_map(events, fn {event, arity} ->
        quote do
          {:event, unquote(event)} ->
            {unquote(arity), &(unquote(Macro.var(event, nil)) / unquote(arity))}
        end
      end)

    info_handler =
      if info in 3..5,
        do: quote(do: {unquote(info), &(handle_info / unquote(info))}),
        else: info

    clauses =
      quote do
        :keys -> unquote(keys)
        :init -> &init/2
        :info -> unquote(info_handler)
        _ -> nil
      end

    quote do
      defp __solve_local_callbacks__, do: unquote({:fn, [], handlers ++ clauses})
    end
  end

  defp local_callbacks(_, _, _) do
    quote do
      defp __solve_local_callbacks__, do: fn _ -> :unknown end
    end
  end

  def reads(module) do
    with true <- function_exported?(module, :__solve_deps_changed__, 0),
         true <- function_exported?(module, :__info__, 1),
         [{:v2, keys}] when is_list(keys) or keys == :all <-
           module.__info__(:attributes)[:solve_dependency_usage] do
      keys
    else
      _ -> :unknown
    end
  end

  # The graph and lifecycle contexts always use the declared specs. Only the
  # private delivery plan may drop a collection input or silence a stream.
  def delivery_specs(specs) do
    Enum.reduce(specs, {specs, %{}}, fn
      {_, %{variant: :collection, dependency_bindings: [_ | _]} = spec}, acc ->
        case reads(spec.module) do
          keys when is_list(keys) -> plan(acc, spec, keys)
          _ -> acc
        end

      _, acc ->
        acc
    end)
  end

  defp plan({specs, plans} = acc, spec, keys) do
    bindings = spec.dependency_bindings
    declared = MapSet.new(bindings, & &1.key)

    with true <- length(keys) < MapSet.size(declared),
         true <- Enum.all?(keys, &MapSet.member?(declared, &1)),
         used = MapSet.new(keys),
         sources = monitored_sources(specs, bindings, used),
         {selected, [_ | _] = omitted} <- select(bindings, used, sources) do
      plan = %{
        guard: {make_ref(), keys},
        omitted: omitted,
        previous: %{},
        source_names: omitted |> Enum.map(& &1.source) |> Enum.uniq(),
        monitor_modules: Enum.uniq(Map.values(sources))
      }

      delivery = Map.put(specs, spec.name, %{spec | dependency_bindings: selected})
      {delivery, Map.put(plans, spec.name, plan)}
    else
      _ -> acc
    end
  end

  # Opaque singletons may implement their own subscription protocol. Check
  # once per source rather than once per alias or child.
  defp monitored_sources(specs, bindings, keys) do
    candidates =
      for %{kind: :single, key: key, source: source} <- bindings,
          not MapSet.member?(keys, key),
          do: source

    for source <- Enum.uniq(candidates),
        module = specs[source].module,
        reads(module) != :unknown,
        into: %{},
        do: {source, module}
  end

  defp select(bindings, keys, sources) do
    {selected, omitted} =
      Enum.flat_map_reduce(bindings, [], fn binding, omitted ->
        cond do
          MapSet.member?(keys, binding.key) ->
            {[binding], omitted}

          binding.kind == :collection ->
            {[], [binding | omitted]}

          Map.has_key?(sources, binding.source) ->
            {[%{binding | kind: :monitor}], [binding | omitted]}

          true ->
            {[binding], omitted}
        end
      end)

    {selected, Enum.reverse(omitted)}
  end

  def changed?(%{guard: {_, keys}, monitor_modules: sources}, module) do
    reads(module) != keys or Enum.any?(sources, &(reads(&1) == :unknown))
  end

  defp inputs(%{module: module} = env, events, info) do
    # A local capture must resolve to the same public function as apply/3.
    # Even generating a capture of an imported name can break compilation.
    handlers = Map.to_list(events)
    handlers = if info in 3..5, do: [{:handle_info, info} | handlers], else: handlers

    [{:init, 2} | handlers]
    |> Enum.flat_map(fn callback ->
      if not Module.defines?(module, callback, :def) or
           Macro.Env.lookup_import(env, callback) != [] do
        throw(:all)
      end

      case callback do
        {:init, 2} -> arguments(module, callback, 1)
        {_, arity} when arity >= 3 -> arguments(module, callback, 2)
        _ -> []
      end
    end)
    |> Enum.uniq()
  catch
    :all -> :all
  end

  defp arguments(module, callback, index) do
    case Module.get_definition(module, callback) do
      {:v1, :def, _, [_ | _] = clauses} ->
        Enum.flat_map(clauses, fn {_, args, guards, body} ->
          {argument, rest} = List.pop_at(args, index)
          keys(argument, [rest, guards, body])
        end)

      _ ->
        throw(:all)
    end
  end

  # A bare map head can bind the values but never the entire map. Reject
  # aliases, computed keys and any use of a variable holding the map, even
  # deps.key: a closure reading one field can capture the entire environment.
  defp keys({:%{}, _, fields}, _) do
    Enum.map(fields, fn
      {key, _} when is_atom(key) -> key
      _ -> throw(:all)
    end)
  end

  defp keys({:_, _, _}, _), do: []

  defp keys({name, _, context}, forms) when is_atom(name) and is_atom(context) do
    if Enum.any?(Macro.prewalker(forms), &match?({^name, _, _}, &1)), do: throw(:all)
    []
  end

  defp keys(_, _), do: throw(:all)
end
