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

  def compile(module, events, info) do
    # Accumulating attributes are returned newest first. A later hook can
    # replace any definition after analysis, including a generated handler.
    with [{Solve.Controller, :__before_compile__} | _] <-
           Module.get_attribute(module, :before_compile),
         nil <- Module.get_attribute(module, :solve_dependency_usage) do
      keys =
        if Module.get_attribute(module, :solve_observes_updates),
          do: :all,
          else: inputs(module, events, info)

      Module.put_attribute(module, :solve_dependency_usage, {:v1, keys})
    else
      _ -> opaque(module)
    end
  end

  def reads(module) do
    with true <- function_exported?(module, :__solve_deps_changed__, 0),
         true <- function_exported?(module, :__info__, 1),
         [{:v1, keys}] when is_list(keys) or keys == :all <-
           module.__info__(:attributes)[:solve_dependency_usage] do
      keys
    else
      _ -> :unknown
    end
  end

  # The graph and lifecycle contexts always use the declared specs. Only the
  # private delivery plan may drop a collection input or silence a stream.
  def delivery_specs(specs) do
    mode = :code.get_mode()

    Enum.reduce(specs, specs, fn
      {name, %{variant: :collection, dependency_bindings: [_ | _]} = spec}, acc ->
        case stable_reads(spec.module, mode) do
          keys when is_list(keys) -> plan(acc, name, spec, keys, mode)
          _ -> acc
        end

      _, acc ->
        acc
    end)
  end

  # Don't freeze an inference across a code reload. Embedded releases have
  # an app-lifetime graph; on interactive nodes only sticky code is stable.
  defp stable_reads(module, mode) do
    if mode == :embedded or :code.is_sticky(module), do: reads(module), else: :unknown
  end

  defp plan(specs, name, spec, keys, mode) do
    bindings = spec.dependency_bindings
    declared = MapSet.new(bindings, & &1.key)

    if length(keys) < MapSet.size(declared) and Enum.all?(keys, &MapSet.member?(declared, &1)) do
      # An opaque singleton may implement its own subscription protocol.
      # Check once per source, not per alias or child.
      opaque =
        for source <- spec.dependencies,
            %{variant: :singleton, module: module} <- [specs[source]],
            stable_reads(module, mode) == :unknown,
            into: MapSet.new(),
            do: source

      selected = select(bindings, MapSet.new(keys), opaque)
      Map.put(specs, name, %{spec | dependency_bindings: selected})
    else
      specs
    end
  end

  defp select(bindings, keys, opaque) do
    Enum.flat_map(bindings, fn binding ->
      cond do
        MapSet.member?(keys, binding.key) -> [binding]
        binding.kind == :collection -> []
        MapSet.member?(opaque, binding.source) -> [binding]
        true -> [%{binding | kind: :monitor}]
      end
    end)
  end

  defp inputs(module, events, info) do
    handlers = for {name, arity} <- events, arity >= 3, do: {name, arity}
    handlers = if info in 3..5, do: [{:handle_info, info} | handlers], else: handlers
    keys = arguments(module, {:init, 2}, 1) ++ Enum.flat_map(handlers, &arguments(module, &1, 2))
    Enum.uniq(keys)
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
