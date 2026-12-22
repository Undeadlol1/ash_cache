defmodule AshCache.Preparations.ReadThrough do
  @moduledoc """
  Read-through caching for a read action.

  On a cache hit the query result is set via `Ash.Query.set_result/2`, so
  the data layer is never called. On a miss, an `after_action` hook caches
  the records the action returns, before the action's own `after_action`
  hooks run, so those hooks run once per read, hit or miss.

  The cache key is derived inside a `before_action` hook, not at
  preparation time: preparations run before the framework has applied
  everything that shapes the result — a `get_by` code interface, for
  example, attaches its primary-key filter after preparations, so a key
  derived earlier would collide the get with the unfiltered read.

  Safety properties:

    * the cache key embeds actor and tenant (`AshCache.Key`), so a hit can
      only return records the same actor/tenant already read through the
      action's full authorization
    * empty results (`[]`/`nil`) are not cached unless `cache_empty?: true`,
      preventing a transient miss from being served for a whole TTL
    * `Ash.Query.set_context(query, %{ash_cache: :bypass})` skips the cache
      for one query
    * identical misses running at once share one data-layer read
      (`AshCache.Coalesce`). The leader's lease is released in an
      `around_transaction` hook, which wraps the whole read, so a failed or
      raising read still lets its waiters go
  """

  use Ash.Resource.Preparation

  alias AshCache.CacheVersion
  alias AshCache.Coalesce
  alias AshCache.Dependencies
  alias AshCache.Key
  alias AshCache.Store

  # A bulk update/destroy selects its target rows through a read action.
  # Caching that selection serves stale rows to a mutation, and a
  # before_action hook on it makes Ash refuse the fully-atomic strategy.
  @impl true
  def prepare(query, opts, context) do
    if query.context[:query_for] in [:bulk_update, :bulk_destroy] do
      query
    else
      # Ties this query's rebuild lease to this query, not to the process:
      # a cached read can run another cached read inside it.
      lease = make_ref()

      query
      |> Ash.Query.before_transaction(&remember_calculations/1)
      |> Ash.Query.before_action(&read_through(&1, opts, context, lease))
      |> Ash.Query.around_transaction(&release_on_exit(&1, &2, lease))
    end
  end

  # Ash empties `query.calculations` just before the before_action hooks
  # run, so they are copied into the context while still there. Loads
  # passed to `Ash.read/2` arrive after preparations, so prepare/3 is too
  # early to read them.
  defp remember_calculations(query) do
    calculations =
      Map.new(query.calculations, fn {name, calculation} ->
        {name, {calculation.module, calculation.opts, calculation.context.arguments}}
      end)

    Ash.Query.set_context(query, %{ash_cache_calculations: calculations})
  end

  # Checked here, not in prepare/3, so `set_context` after `for_read` works.
  defp read_through(%{context: %{ash_cache: :bypass}} = query, _opts, _context, _lease),
    do: query

  defp read_through(query, opts, context, lease) do
    store = Keyword.fetch!(opts, :store)
    key = build_key(query, store, opts, context)

    case Store.get(store, key) do
      {:ok, nil} ->
        rebuild(query, store, key, opts, context, lease)

      {:ok, records} ->
        emit_read_event(:hit, query, store)
        serve(query, records)

      {:error, reason} ->
        emit_read_event(:miss, query, store, error: reason)
        query
    end
  end

  defp rebuild(query, store, key, opts, context, lease) do
    case Coalesce.join({store, key}, query.resource) do
      {:shared, records} ->
        emit_read_event(:hit, query, store)
        serve(query, records)

      :retry ->
        read_through(query, opts, context, lease)

      :lead ->
        Process.put({:ash_cache_lease, lease}, {store, key})
        lead(query, store, key, opts, lease)

      :alone ->
        emit_read_event(:miss, query, store, error: nil)
        cache_after_read(query, store, key, opts, lease)
    end
  end

  # Looks once more: the previous rebuild may have finished between this
  # request's miss and it taking the lead.
  defp lead(query, store, key, opts, lease) do
    case Store.get(store, key) do
      {:ok, records} when not is_nil(records) ->
        release(lease, {:ok, records})
        emit_read_event(:hit, query, store)
        serve(query, records)

      _miss_or_error ->
        emit_read_event(:miss, query, store, error: nil)
        cache_after_read(query, store, key, opts, lease)
    end
  end

  # Ash loads the query's aggregates onto a set result by reading this
  # action again, which hits this cache again, and so on forever. The
  # cached records already hold them: their aggregates are part of the key.
  defp release_on_exit(query, callback, lease) do
    callback.(query)
  after
    release(lease, :failed)
  end

  defp release(lease, outcome) do
    case Process.delete({:ash_cache_lease, lease}) do
      nil -> :ok
      key -> Coalesce.release(key, outcome)
    end
  end

  defp emit_read_event(event, query, store, extra_metadata \\ []) do
    metadata = %{resource: query.resource, action: query.action.name, store: store}

    :telemetry.execute(
      [:ash_cache, :read, event],
      %{},
      Map.merge(metadata, Map.new(extra_metadata))
    )
  end

  defp build_key(query, store, opts, context) do
    version =
      CacheVersion.for_key(store, query.resource, Keyword.get(opts, :clear_when_changed, []))

    # The actor is read from the query at hook time: one passed only to
    # `Ash.read/2` is applied after preparations run, so the preparation
    # context may not hold it.
    #
    # Everything shaping the result set must be keyed on. `Ash.get/2` and
    # get_by interfaces never touch `arguments`, and pagination is applied
    # after this hook — so `filter` and `page` cannot be inferred from the
    # rest, and omitting either collides distinct queries onto one entry.
    query_shape = %{
      arguments: query.arguments,
      filter: query.filter,
      sort: query.sort,
      limit: query.limit,
      offset: query.offset,
      page: query.page,
      distinct: query.distinct,
      distinct_sort: query.distinct_sort,
      combination_of: query.combination_of,
      select: query.select,
      load: query.load,
      # `Ash.Query.load/2` puts calculations and aggregates here, not in `load`.
      calculations: Map.get(query.context, :ash_cache_calculations, %{}),
      aggregates: query.aggregates
    }

    Key.build(query.resource, query.action.name, query_shape, version,
      actor: actor_of(query, context),
      tenant: query.tenant
    )
  end

  defp actor_of(query, context) do
    case query.context do
      %{private: %{actor: actor}} -> actor
      _no_actor_on_query -> Map.get(context, :actor)
    end
  end

  defp cache_after_read(query, store, key, opts, lease) do
    ttl = Keyword.fetch!(opts, :ttl)
    cache_empty? = Keyword.get(opts, :cache_empty?, false)
    store_opts = Keyword.put(Keyword.get(opts, :store_options, []), :ttl, ttl)

    hook = fn read, rows ->
      records = with_next_page_row(read, rows)

      # ponytail: a query with combinations is never cached, because the dependency check does not walk the combinations' own filters; walk them in AshCache.Dependencies to lift this.
      if query.combination_of == [] and cacheable?(records, cache_empty?) and
           Dependencies.all_known?(query, records, Keyword.get(opts, :clear_when_changed, [])) and
           Store.put(store, key, records, store_opts) == :ok do
        mark_served_or_stored(query)
      end

      release(lease, {:ok, records})

      {:ok, rows}
    end

    # Put first by hand, not with `Ash.Query.after_action/2`: that appends or
    # prepends by an app-wide Ash setting, and the action's own hooks must
    # never run before this one, or a hit would run them a second time over
    # rows they already changed.
    %{query | after_action: [hook | query.after_action]}
  end

  # Ash 3.39 and newer drop the page's extra row before this hook and keep
  # only "there is a next page". A hit runs the same code over the stored rows,
  # so one row is put back for it to drop, or every cached page would be the last.
  defp with_next_page_row(%{context: %{pagination_more?: true}}, [_ | _] = rows),
    do: rows ++ [List.last(rows)]

  defp with_next_page_row(_read, rows), do: rows

  @doc false
  @spec take_served_or_stored(reference()) :: boolean()
  def take_served_or_stored(mark), do: Process.delete({:ash_cache_call, mark}) == true

  defp mark_served_or_stored(%{context: %{ash_cache_call: mark}}),
    do: Process.put({:ash_cache_call, mark}, true)

  defp mark_served_or_stored(_query), do: :ok

  defp cacheable?(records, cache_empty?), do: cache_empty? or records not in [nil, []]

  # The rows already hold the aggregates they were cached with. Left on the
  # query, Ash would compute them again over rows it was handed, and that
  # load never returns.
  defp serve(query, records) do
    mark_served_or_stored(query)

    query
    |> Ash.Query.unset(:aggregates)
    |> Ash.Query.set_result({:ok, records})
  end
end
