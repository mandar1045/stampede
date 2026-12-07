defmodule Stampede.Probe.Queries do
  @moduledoc false

  # Runs on the application's node, loaded there by Stampede.Probe. Times
  # the app's Ecto queries by their SQL, in a table of the same rows as
  # Stampede.Metrics, keyed by a number for each query, with the query's text
  # alongside. Parameters are never kept: Ecto sends them apart from the SQL,
  # and quoted strings and numbers written into the SQL itself become `?`.
  #
  # It runs inside every query the app makes, so the SQL is only cleaned up
  # the first time it's seen, and a few thousand of those are remembered.

  alias Stampede.Metrics

  @queries 500
  @callers_every 1_000
  @remembered 5_000
  @length 1_000

  # Every query in the app looks its SQL up here.
  def new,
    do: :ets.new(__MODULE__, [:public, :set, write_concurrency: true, read_concurrency: true])

  def record(table, query, duration, own \\ [])

  def record(table, query, duration, own) when is_binary(query) and is_integer(duration) do
    {id, new?} = id(table, query)
    Metrics.record_quietly(table, id, duration)
    if own != [] and (new? or :rand.uniform(@callers_every) == 1), do: caller(table, id, own)
  end

  # Adapters that don't speak SQL are timed together.
  def record(table, _query, duration, _own) when is_integer(duration) do
    :ets.insert_new(table, {{:text, 1}, "queries without SQL"})
    Metrics.record_quietly(table, 1, duration)
  end

  def record(_table, _query, _duration, _own), do: :ok

  # Which of the app's own functions ran the query, from the stack of the
  # process that ran it, as Ecto times a query there. Only now and then: the
  # first time the SQL is seen, then about once in this many.
  defp caller(table, id, own) do
    with {:current_stacktrace, stack} <- Process.info(self(), :current_stacktrace),
         {module, function, arity, location} <- Enum.find(stack, &own?(table, &1, own)) do
      name =
        Stampede.Probe.Work.mfa(
          {module, function, if(is_list(arity), do: length(arity), else: arity)}
        )

      at = if location[:line], do: " (#{location[:file]}:#{location[:line]})", else: ""
      key = {:caller, id, name <> at}
      :ets.update_counter(table, key, 1, {key, 0})
    end
  end

  defp own?(table, {module, _function, _arity, _location}, own) do
    case :ets.lookup(table, {:own, module}) do
      # The probe's own frames are on the stack too, as it's asking.
      _any when module in [__MODULE__, Stampede.Probe.Agent] ->
        false

      [{_key, own?}] ->
        own?

      [] ->
        own? =
          case :application.get_application(module) do
            {:ok, app} -> Enum.member?(own, app)
            :undefined -> false
          end

        :ets.insert(table, {{:own, module}, own?})
        own?
    end
  end

  defp id(table, query) do
    raw = {:raw, :erlang.phash2(query)}

    case :ets.lookup(table, raw) do
      [{_raw, id}] ->
        {id, false}

      [] ->
        text = normalize(query)
        id = :erlang.phash2(text)

        {id, new?} =
          cond do
            :ets.member(table, {:text, id}) ->
              {id, false}

            :ets.update_counter(table, :distinct, 1, {:distinct, 0}) <= @queries ->
              {id, :ets.insert_new(table, {{:text, id}, text})}

            # Past this many queries, the rest are timed together.
            true ->
              :ets.insert_new(table, {{:text, 0}, "other queries"})
              {0, false}
          end

        if :ets.update_counter(table, :remembered, 1, {:remembered, 0}) <= @remembered do
          :ets.insert(table, {raw, id})
        end

        {id, new?}
    end
  end

  @doc false
  def normalize(query) do
    query
    |> :re.replace("'(?:[^']|'')*'", "?", [:global, :unicode])
    |> :re.replace("(?<![\\w$.])-?\\d+(?:\\.\\d+)?(?:[eE][-+]?\\d+)?(?![\\w.])", "?", [
      :global,
      :unicode
    ])
    |> :re.replace("\\s+", " ", [:global, :unicode])
    |> IO.iodata_to_binary()
    |> String.trim()
    |> String.slice(0, @length)
  end

  # The texts of the queries in `rows`, by id.
  def texts(rows), do: for({{:text, id}, text} <- rows, into: %{}, do: {id, text})
end
