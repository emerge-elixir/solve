defmodule Solve.Runtime.Turn do
  @moduledoc false

  alias Solve.{Collection, DependencyUpdate}

  # Keep a single key as an atom. Repeated aliases retain declaration order.
  # Any collection binding still needs the general turn for filters and edits.
  def singleton_keys(%{variant: :singleton, params: params} = spec)
      when params not in [nil, false] do
    if Enum.all?(spec.dependency_bindings, &(&1.kind == :single)) do
      spec.dependency_bindings
      |> Enum.group_by(& &1.source, & &1.key)
      |> Map.new(fn
        {source, [key]} -> {source, key}
        group -> group
      end)
    else
      %{}
    end
  end

  def singleton_keys(_), do: %{}

  # Full seeds and collection projections use the same singleton lifecycle
  # decision as indexed updates. Planning never sends to a worker.
  def plan(s) do
    {deps, versions, edits} = inputs(s)
    stale = stale_filters(s, deps, versions)
    next = %{s | deps: deps, versions: versions, edits: edits, stale_filters: stale}
    decide(next, {:full, s.versions})
  end

  def plan(s, keys, u) do
    # Params see every alias at the new value in one decision. Only the
    # retained worker processes the individual binding transitions.
    {deps, versions} =
      if is_atom(keys) do
        {Map.put(s.deps, keys, u.exposed_state), Map.put(s.versions, keys, u.version)}
      else
        put_aliases(keys, u, s.deps, s.versions)
      end

    inputs = Map.put(s.inputs, u.controller_name, u)
    next = %{s | inputs: inputs, deps: deps, versions: versions}
    decide(next, input(s, keys, u.version, u.exposed_state))
  end

  defp put_aliases([], _, deps, versions), do: {deps, versions}

  defp put_aliases([key | rest], u, deps, versions) do
    put_aliases(rest, u, Map.put(deps, key, u.exposed_state), Map.put(versions, key, u.version))
  end

  defp decide(s, change) do
    ctx = %{dependencies: s.deps, app_params: s.app_params}
    params = resolve_params(s.spec.params, ctx)

    case s.spec.variant do
      :singleton -> singleton(s, params, change)
      :collection -> collection(s, params, ctx)
    end
  end

  defp singleton(s, params, change) do
    # Retention uses ==, but a restart must use the latest exact params.
    row = if params, do: %{params: params, callbacks: s.spec.callbacks}
    desired = if row, do: %{s.name => row}, else: %{}
    worker = Map.get(s.targets, s.name)

    action =
      cond do
        is_nil(worker) -> if row, do: :start, else: :off
        retain?(worker, row) -> {:retain, worker.pid, delivery(s, change)}
        true -> :retire
      end

    {:ok, %{s | desired: desired}, action}
  end

  defp delivery(s, {:full, previous}), do: message(s, changes(s, previous))
  defp delivery(_, input), do: input

  defp collection(s, params, ctx) do
    with {:ok, plan} <- desired(s, params, ctx) do
      next = %{s | desired: plan.wanted, ids: plan.ids}
      {:ok, next, {stops(s.targets, plan), Enum.reverse(plan.starts), Enum.reverse(plan.kept)}}
    end
  end

  defp resolve_params(fun, ctx) when is_function(fun, 1), do: fun.(ctx)
  defp resolve_params(value, _ctx), do: value

  defp retain?(%{params: old}, %{params: new}), do: old == new
  defp retain?(_, _), do: false

  defp inputs(%{spec: %{params: params}}) when params in [nil, false], do: {%{}, %{}, %{}}

  defp inputs(s) do
    Enum.reduce(s.spec.dependency_bindings, {%{}, %{}, %{}}, fn b, {deps, versions, edits} ->
      u = Map.fetch!(s.inputs, b.source)
      {value, edit} = binding(s, b, u)
      edits = if edit, do: Map.put(edits, b.key, edit), else: edits
      {Map.put(deps, b.key, value), Map.put(versions, b.key, u.version), edits}
    end)
  end

  defp binding(s, %{filter: filter} = b, u) when is_function(filter, 2) do
    old = Map.get(s.deps, b.key)
    edit = Map.get(s.edits, b.source)

    cond do
      is_nil(old) or is_map_key(s.stale_filters, b.key) ->
        {project(u.exposed_state, filter), nil}

      edit != nil ->
        project_edit(u.exposed_state, filter, old, edit)

      u.version == Map.get(s.versions, b.key) ->
        # An unrelated input can still change this predicate's result.
        {value, _} = project_edit(u.exposed_state, filter, old, {:same, %{}})
        {value, nil}

      true ->
        {project(u.exposed_state, filter), nil}
    end
  end

  defp binding(s, b, u) do
    edit = Map.get(s.edits, b.source)
    {u.exposed_state, if(edit && is_map_key(s.deps, b.key), do: edit)}
  end

  @empty %{wanted: %{}, ids: [], starts: [], kept: []}

  defp desired(_, params, _) when params in [false, nil], do: {:ok, @empty}

  defp desired(%{spec: spec} = s, _params, ctx) do
    case spec.collect.(ctx) do
      entries when is_list(entries) and map_size(spec.callbacks) == 0 ->
        prefix(s, entries, s.ids, [])

      entries when is_list(entries) ->
        collect(s, entries, @empty, %{})

      value ->
        {:error, {:invalid_collect_result, spec.name, value}}
    end
  rescue
    error -> {:error, {:collect_failed, spec.name, error}}
  end

  # Matching the previous ordered IDs proves uniqueness up to this point.
  # Limit reuse to plain entries with no callbacks or backing storage that
  # could differ even when the new terms compare exactly equal.
  defp prefix(s, [], [], kept), do: {:ok, %{@empty | wanted: s.desired, ids: s.ids, kept: kept}}

  defp prefix(s, [{id, params} | rest] = entries, [id | ids], kept)
       when (is_atom(id) or is_integer(id)) and (is_integer(params) or is_atom(params)) and
              params not in [nil, false] do
    key = {s.name, id}

    with %{params: ^params, callbacks: callbacks} = row when map_size(callbacks) == 0 <-
           Map.get(s.desired, key),
         true <- retain?(Map.get(s.targets, key), row) do
      prefix(s, rest, ids, [key | kept])
    else
      _ -> resume(s, entries, kept)
    end
  end

  defp prefix(s, entries, _, kept), do: resume(s, entries, kept)

  defp resume(s, entries, []), do: collect(s, entries, @empty, %{})

  defp resume(s, entries, kept) do
    # Seed duplicate detection with just the matched prefix. The remaining
    # entries may replace, reorder or remove any of the other old IDs.
    plan = %{
      @empty
      | wanted: Map.take(s.desired, kept),
        ids: Enum.map(kept, &elem(&1, 1)),
        kept: kept
    }

    collect(s, entries, plan, %{})
  end

  # Only build a plan here. Even an inactive final entry can invalidate it.
  defp collect(_s, [], plan, _inactive), do: {:ok, %{plan | ids: Enum.reverse(plan.ids)}}

  defp collect(s, [entry | rest], plan, inactive) do
    with {:ok, {id, params, callbacks}} <- normalize_entry(s.name, entry) do
      cond do
        is_map_key(inactive, id) or is_map_key(plan.wanted, {s.name, id}) ->
          {:error, {:duplicate_collected_id, s.name, id}}

        params in [nil, false] ->
          collect(s, rest, plan, Map.put(inactive, id, true))

        true ->
          key = {s.name, id}

          row = %{
            params: params,
            callbacks: Map.merge(s.spec.callbacks, callbacks),
            event_ref: event_ref(Map.get(s.desired, key))
          }

          plan = classify(s, key, row, plan, [id | plan.ids])
          collect(s, rest, plan, inactive)
      end
    end
  end

  defp classify(s, key, row, plan, ids) do
    wanted = Map.put(plan.wanted, key, row)

    if retain?(Map.get(s.targets, key), row),
      do: %{plan | wanted: wanted, ids: ids, kept: [key | plan.kept]},
      else: %{plan | wanted: wanted, ids: ids, starts: [key | plan.starts]}
  end

  # Unique active keys partition into starts and retained targets. If every
  # target is retained there is no need to walk the old population.
  defp stops(targets, plan) when map_size(targets) == map_size(plan.wanted) - length(plan.starts),
    do: []

  defp stops(targets, %{kept: []}), do: for({key, _} <- targets, do: key)

  defp stops(targets, plan) do
    starts = Map.from_keys(plan.starts, true)

    for {key, _} <- targets,
        not is_map_key(plan.wanted, key) or is_map_key(starts, key),
        do: key
  end

  # The previous collect decision, not a worker or a delayed membership
  # announcement, determines whether this ID is continuously present.
  defp event_ref(nil), do: make_ref()
  defp event_ref(row), do: row.event_ref

  def forward_items(_s, [], _previous), do: :ok

  def forward_items(s, kept, previous) do
    # Every retained item was seeded or sent through the previous turn.
    # This says nothing about how far its worker has processed the mailbox.
    shared = batch(s, previous.versions)
    Enum.each(kept, fn key -> forward(s, key, previous.desired[key].callbacks, shared) end)
  end

  def catch_up(s, key, opts) do
    # The original opening seed may predate the latest collection patch.
    full = batch(%{s | edits: %{}}, opts[:dependency_versions])
    forward(s, key, opts[:callbacks], full)
  end

  defp forward(s, key, previous_callbacks, {changes, message}) do
    callbacks = s.desired[key].callbacks
    pid = s.targets[key].pid

    # Changed callbacks and inputs must arrive in one mailbox turn.
    cond do
      callbacks !== previous_callbacks ->
        GenServer.cast(pid, {:inputs, s.token, callbacks, changes})

      changes != [] ->
        GenServer.cast(pid, message)

      true ->
        :ok
    end
  end

  defp batch(s, previous) do
    changes = changes(s, previous)
    {changes, message(s, changes)}
  end

  defp message(_, []), do: nil
  defp message(s, [%DependencyUpdate{op: :replace} = u]), do: input(s, u.key, u.version, u.value)
  defp message(s, changes), do: {:inputs, s.token, changes}

  defp input(s, keys, version, value), do: {:input, s.token, s.app, keys, version, value}

  defp changes(s, previous) do
    for b <- s.spec.dependency_bindings, previous[b.key] != s.versions[b.key] do
      case s.edits[b.key] do
        nil ->
          DependencyUpdate.replace(s.app, b.key, Map.fetch!(s.deps, b.key), s.versions[b.key])

        {ids, puts} ->
          {:patch, DependencyUpdate.replace(s.app, b.key, nil, s.versions[b.key]), ids, puts}
      end
    end
  end

  # An unrelated input can re-evaluate a reloaded predicate. Params see
  # the new result, but retained workers still have the previous projection
  # until that collection publishes. Send a full value on its next edit.
  defp stale_filters(s, deps, versions) do
    for %{key: key, filter: filter} <- s.spec.dependency_bindings,
        is_function(filter, 2),
        versions[key] == s.versions[key],
        is_map_key(s.stale_filters, key) or Map.get(deps, key) !== Map.get(s.deps, key),
        into: %{},
        do: {key, true}
  end

  defp normalize_entry(source, {id, opts}) when is_list(opts) do
    if Keyword.keyword?(opts) do
      callbacks = Keyword.get(opts, :callbacks) || %{}

      if is_map(callbacks),
        do: {:ok, {id, Keyword.get(opts, :params, true), callbacks}},
        else: {:error, {:invalid_callbacks, source, callbacks}}
    else
      {:ok, {id, opts, %{}}}
    end
  end

  defp normalize_entry(_source, {id, params}), do: {:ok, {id, params, %{}}}
  defp normalize_entry(source, entry), do: {:error, {:invalid_collect_entry, source, entry}}

  defp project(collection, filter) do
    {ids, items} = filter_rows(collection.ids, collection.items, filter, {%{}, %{}}, [], %{})
    %Collection{ids: ids, items: items}
  end

  # Source edits identify changed values, never predicate results. Keep the
  # order scan even when no rows changed. A structural edit must use fresh
  # IDs, since equality does not imply shared backing storage.
  defp project_edit(collection, filter, old, {order, changed}) do
    base = {old.items, changed}

    {ids, puts} =
      if order == :same do
        match_order(collection, filter, base, old.ids)
      else
        filter_rows(collection.ids, collection.items, filter, base, [], %{})
      end

    value =
      if ids == :same and map_size(puts) == 0, do: old, else: Collection.patch(old, ids, puts)

    {value, {ids, puts}}
  end

  # Compare selected IDs in order, without building a new list on a match.
  # On divergence copy only the matched prefix; never repeat a predicate.
  defp match_order(collection, filter, base, ids) do
    case matching(collection.ids, collection.items, filter, base, ids, %{}) do
      {:same, _} = same ->
        same

      {remaining, suffix, puts} ->
        prefix = Enum.take(ids, length(ids) - length(remaining))
        {prefix ++ suffix, puts}
    end
  end

  defp matching([], _rows, _filter, _base, [], puts), do: {:same, puts}
  defp matching([], _rows, _filter, _base, remaining, puts), do: {remaining, [], puts}

  defp matching([id | rest], rows, filter, {_, changed} = base, expected, puts) do
    value = Map.fetch!(rows, id)

    case {filter.(id, value), expected} do
      {skip, _} when skip in [nil, false] ->
        matching(rest, rows, filter, base, expected, puts)

      {_, [^id | tail]} ->
        puts = if is_map_key(changed, id), do: Map.put(puts, id, value), else: puts
        matching(rest, rows, filter, base, tail, puts)

      _ ->
        puts = include(base, puts, id, value)
        {suffix, puts} = filter_rows(rest, rows, filter, base, [id], puts)
        {expected, suffix, puts}
    end
  end

  defp filter_rows([], _rows, _filter, _base, ids, puts), do: {Enum.reverse(ids), puts}

  defp filter_rows([id | rest], rows, filter, base, ids, puts) do
    value = Map.fetch!(rows, id)

    if filter.(id, value),
      do: filter_rows(rest, rows, filter, base, [id | ids], include(base, puts, id, value)),
      else: filter_rows(rest, rows, filter, base, ids, puts)
  end

  defp include({previous, changed}, puts, id, value) do
    if is_map_key(changed, id) or not is_map_key(previous, id),
      do: Map.put(puts, id, value),
      else: puts
  end
end
