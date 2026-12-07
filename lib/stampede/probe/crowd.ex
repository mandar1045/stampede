defmodule Stampede.Probe.Crowd do
  @moduledoc false

  # Runs on the application's node, loaded there by Stampede.Crowd. Watches
  # what the app's users do, from Phoenix's and LiveView's telemetry, and
  # adds it up as it goes into a model of the crowd: which step follows
  # which, the pause before each, how many steps a session has, and how many
  # sessions start each minute. Steps are kept by the names of their routes,
  # views, events and topics, never the values in them. A session is told
  # apart by a hash, salted for this recording only, of what the app knows it
  # by: its CSRF token, a session cookie, or its connection. Nothing is kept
  # on the node once the recording is over.

  @events [
    [:phoenix, :router_dispatch, :stop],
    [:phoenix, :live_view, :mount, :start],
    [:phoenix, :live_view, :handle_params, :start],
    [:phoenix, :live_view, :handle_event, :start],
    [:phoenix, :channel_joined],
    [:phoenix, :channel_handled_in]
  ]

  # Topics of LiveView, its uploads and live reload, not of the app's channels.
  @internal_topics ["lv:", "lvu:", "phoenix:"]

  # Past this many sessions at once, new ones aren't followed.
  @max_sessions 200_000
  # Pauses are kept in buckets 10% apart.
  @bucket :math.log(1.1)
  @shard :"$shard"

  # Starts recording, for `milliseconds` at most, sampling `per_10_000` of
  # the sessions out of 10,000. A session idle for `idle` milliseconds is
  # over. It stops by itself if `owner` goes away.
  def start(owner, milliseconds, per_10_000, idle) do
    caller = self()

    pid =
      spawn(fn ->
        Process.put(:"$initial_call", {Stampede.Probe, :crowd, 0})
        table = :ets.new(__MODULE__, [:public, :set, write_concurrency: true])
        :ets.insert(table, {:started, now()})

        config = %{
          table: table,
          salt: salt(),
          sample: per_10_000,
          idle: idle,
          recorder: self()
        }

        attached? = attach(config)
        send(caller, {:crowd_started, self(), attached?})
        monitor = Process.monitor(owner)
        Process.send_after(self(), :time_up, milliseconds)
        Process.send_after(self(), :close_idle, min(idle, 10_000))
        loop(%{config | recorder: self()} |> Map.put(:monitor, monitor))
      end)

    receive do
      {:crowd_started, ^pid, true} -> {:ok, pid}
      {:crowd_started, ^pid, false} -> {:error, "telemetry isn't running on #{node()}"}
    after
      5_000 -> {:error, "the recorder didn't start on #{node()}"}
    end
  end

  # Stops recording, and returns the model's rows.
  def stop(pid) do
    ref = Process.monitor(pid)
    send(pid, {:stop, self()})

    receive do
      {:crowd_rows, ^pid, rows} ->
        Process.demonitor(ref, [:flush])
        {:ok, rows}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:error, "the recorder stopped: #{inspect(reason)}"}
    after
      30_000 -> {:error, "the recorder didn't answer"}
    end
  end

  # How many events and sessions it has recorded so far.
  def progress(pid) do
    send(pid, {:progress, self()})

    receive do
      {:crowd_progress, ^pid, progress} -> progress
    after
      5_000 -> nil
    end
  end

  defp loop(%{monitor: monitor} = state) do
    receive do
      :close_idle ->
        close_idle(state, now() - state.idle)
        Process.send_after(self(), :close_idle, min(state.idle, 10_000))
        loop(state)

      {:progress, from} ->
        send(from, {:crowd_progress, self(), progress_counts(state.table)})
        loop(state)

      {:detach, _reason} ->
        detach()
        loop(state)

      :time_up ->
        detach()
        loop(state)

      {:stop, from} ->
        detach()
        # Sessions still going are over where the recording ends.
        close_idle(state, :all)
        send(from, {:crowd_rows, self(), [{:step_cost, cost(state)} | rows(state.table)]})

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        detach()
    end
  end

  defp salt do
    if Code.ensure_loaded?(:crypto), do: :crypto.strong_rand_bytes(16), else: :rand.bytes(16)
  end

  # What following a step costs, in nanoseconds of this node's CPU, timed on
  # made-up steps in a table of their own. Timing the app's own steps would
  # count the time they waited for a scheduler, which the app was busy with.
  @calibration 2_000

  defp cost(state) do
    scratch = :ets.new(__MODULE__, [:public, :set, write_concurrency: true])
    config = %{state | table: scratch, sample: 10_000}
    :ets.insert(scratch, {:started, now()})

    conn = %{
      method: "GET",
      private: %{},
      req_cookies: %{},
      req_headers: [{"authorization", "made up"}],
      remote_ip: {127, 0, 0, 1}
    }

    metadata = %{conn: conn, route: "/made/up/:id", plug: __MODULE__}
    event = [:phoenix, :router_dispatch, :stop]
    started = System.monotonic_time()
    for _ <- 1..@calibration, do: handle(event, %{duration: 0}, metadata, config)
    elapsed = System.monotonic_time() - started
    :ets.delete(scratch)
    div(System.convert_time_unit(elapsed, :native, :nanosecond), @calibration)
  end

  defp progress_counts(table) do
    %{
      events: total(table, :events),
      sessions: total(table, :sessions),
      active: total(table, :active)
    }
  end

  defp rows(table) do
    for row <- table |> :ets.tab2list() |> unshard(),
        key = elem(row, 0),
        match?({:t, _, _}, key) or match?({:p, _, _, _}, key) or match?({:step, _}, key) or
          match?({:arrival, _}, key) or match?({:length, _}, key) or
          key in [:started, :events, :sessions, :ignored, :already_going],
        do: row
  end

  defp attach(config) do
    if Code.ensure_loaded?(:telemetry) and Process.whereis(:telemetry_handler_table) != nil do
      :ok =
        :telemetry.attach_many(handler(config.recorder), @events, &__MODULE__.handle/4, config)

      true
    else
      false
    end
  end

  defp detach do
    if Code.ensure_loaded?(:telemetry) and Process.whereis(:telemetry_handler_table) != nil,
      do: :telemetry.detach(handler(self()))
  end

  defp handler(recorder), do: {__MODULE__, recorder}

  @doc false
  def handle(event, measurements, metadata, config) do
    case step(event, measurements, metadata, config.table) do
      {key, name, info, at, {sent, set}} ->
        add(config, key, name, info, at, carry(config, sent, key))
        remember(config, set, key, at)

      {:cookies, key, {sent, set}, at} ->
        if carry(config, sent, key) == :skip and room?(config.table),
          do: :ets.insert(config.table, {{:skip, session_id(config, key)}, at})

        remember(config, set, key, at)

      {key, name, info, at} ->
        add(config, key, name, info, at, nil)

      nil ->
        :ok
    end
  rescue
    # A recording never breaks the app: at the first sign of trouble, it stops.
    exception ->
      send(config.recorder, {:detach, exception})
      :ok
  end

  ## Steps, by name only

  defp step([:phoenix, :router_dispatch, :stop], measurements, %{conn: conn} = metadata, _table) do
    cond do
      metadata[:route] == nil ->
        nil

      # A request that renders a LiveView isn't a step, as its mount is, but
      # it can set the session's cookie, as the first page does.
      metadata[:plug] == Phoenix.LiveView.Plug ->
        {:cookies, http_key(conn), {session_cookie(conn), response_cookie(conn)}, now()}

      true ->
        at = now() - System.convert_time_unit(measurements[:duration] || 0, :native, :millisecond)
        name = "#{conn.method} #{metadata.route}"
        info = %{kind: "http", method: conn.method, route: metadata.route}
        {http_key(conn), name, info, at, {session_cookie(conn), response_cookie(conn)}}
    end
  end

  # Each LiveView process's page and session are kept in the recorder's
  # table, not the app's process, as only its mount says what the session is.
  defp step([:phoenix, :live_view, :mount, :start], _measurements, metadata, table) do
    socket = metadata[:socket]

    # The first render comes over HTTP, and is the same page.
    if socket && connected?(socket) do
      route = route(socket, metadata[:uri])
      key = live_key(metadata, socket)
      :ets.insert(table, {{:lv, self()}, route, key})
      {key, "live #{route}", %{kind: "live", route: route, view: inspect(socket.view)}, now()}
    end
  end

  defp step([:phoenix, :live_view, :handle_params, :start], _measurements, metadata, table) do
    socket = metadata[:socket]

    with true <- socket != nil and connected?(socket),
         [{_lv, page, key}] <- :ets.lookup(table, {:lv, self()}),
         route = route(socket, metadata[:uri]),
         # handle_params follows each mount, on the same page.
         true <- page != route do
      :ets.insert(table, {{:lv, self()}, route, key})
      {key, "patch #{route}", %{kind: "patch", route: route, view: inspect(socket.view)}, now()}
    else
      _same_page_or_unknown -> nil
    end
  end

  defp step([:phoenix, :live_view, :handle_event, :start], _measurements, metadata, table) do
    socket = metadata[:socket]

    with true <- socket != nil and connected?(socket),
         [{_lv, _page, key}] <- :ets.lookup(table, {:lv, self()}) do
      view = inspect(socket.view)
      event = metadata[:event]
      info = %{kind: "event", view: view, event: event, params: shape(metadata[:params])}
      {key, "event #{view} #{event}", info, now()}
    else
      _unknown -> nil
    end
  end

  defp step([:phoenix, :channel_joined], _measurements, %{socket: socket, result: :ok}, _table) do
    topic = socket.topic

    if not String.starts_with?(topic, @internal_topics) do
      template = topic(topic)
      key = {:transport, socket.transport_pid}
      info = %{kind: "join", topic: template, path: socket_path(socket)}
      {key, "join #{template}", info, now()}
    end
  end

  defp step([:phoenix, :channel_handled_in], _measurements, metadata, _table) do
    socket = metadata[:socket]
    topic = socket && socket.topic

    if topic && not String.starts_with?(topic, @internal_topics) do
      template = topic(topic)
      event = metadata[:event]
      info = %{kind: "push", topic: template, event: event, params: shape(metadata[:params])}
      {{:transport, socket.transport_pid}, "push #{template} #{event}", info, now()}
    end
  end

  defp step(_event, _measurements, _metadata, _table), do: nil

  defp connected?(socket), do: socket.transport_pid != nil

  # The route the URL matched, such as /posts/:id.
  defp route(socket, uri) when is_binary(uri) do
    path = URI.parse(uri).path || "/"

    # Through apply, as Stampede doesn't depend on Phoenix.
    router = Phoenix.Router

    case socket.router &&
           apply(router, :route_info, [socket.router, "GET", path, socket.host_uri.host]) do
      %{route: route} -> route
      _no_match -> "?"
    end
  rescue
    _cannot_tell -> "?"
  end

  defp route(_socket, _uri), do: "?"

  # Where the socket is mounted in the endpoint, such as /socket.
  defp socket_path(socket) do
    case List.keyfind(socket.endpoint.__sockets__(), socket.handler, 1) do
      {path, _handler, _opts} -> path
      nil -> "/socket"
    end
  rescue
    _cannot_tell -> "/socket"
  end

  # The part of a topic before its first ":", as the rest is often an id.
  defp topic(topic) do
    case String.split(topic, ":", parts: 2) do
      [prefix, _rest] -> prefix <> ":*"
      [topic] -> topic
    end
  end

  # The keys of what was sent, with what kind of value each had, as a
  # generated scenario has to send something of the same shape.
  defp shape(%{} = params) do
    params
    # _target says which field changed, and is a name too. Other keys that
    # start with _ are the framework's, such as the CSRF token.
    |> Enum.reject(fn {key, _value} ->
      not is_binary(key) or (String.starts_with?(key, "_") and key != "_target")
    end)
    |> Enum.take(20)
    |> Map.new(fn {key, value} -> {key, kind(value)} end)
  end

  defp shape(_other), do: %{}

  defp kind(%{} = map), do: shape(map)
  defp kind(value) when is_binary(value), do: "string"
  defp kind(value) when is_number(value), do: "number"
  defp kind(value) when is_boolean(value), do: "boolean"
  defp kind(value) when is_list(value), do: "list"
  defp kind(_value), do: "other"

  ## Sessions

  # The app knows a browser by its session, which its LiveViews get too, or
  # an API client by its authorization header, or else by a session cookie,
  # or where it came from. Only a salted hash of it is kept.
  defp http_key(conn) do
    session =
      case conn.private do
        %{plug_session: %{} = session} -> session_key(session)
        _none -> nil
      end

    cond do
      session -> session
      auth = header(conn, "authorization") -> {:auth, auth}
      cookie = session_cookie(conn) -> {:cookie, cookie}
      true -> {:peer, conn.remote_ip, header(conn, "user-agent")}
    end
  end

  defp session_cookie(conn) do
    conn.req_cookies
    |> Enum.filter(fn {name, _value} -> String.starts_with?(name, "_") end)
    |> Enum.max_by(fn {_name, value} -> byte_size(value) end, fn -> nil end)
    |> case do
      nil -> nil
      {_name, value} -> value
    end
  rescue
    _unfetched -> nil
  end

  # The session cookie the response set, when the session changed.
  defp response_cookie(conn) do
    conn
    |> Map.get(:resp_cookies, %{})
    |> Enum.filter(fn {name, cookie} ->
      String.starts_with?(name, "_") and is_binary(cookie[:value])
    end)
    |> Enum.max_by(fn {_name, cookie} -> byte_size(cookie.value) end, fn -> nil end)
    |> case do
      nil -> nil
      {_name, cookie} -> cookie.value
    end
  end

  # A session can change what the app knows it by, as at a login, which
  # starts a new session, or when a flash message is shown and taken out.
  # The browser is the same: it sends the cookie the last response set. So a
  # request that brings a cookie a response set before carries on what was
  # decided for that session: followed, under what the app knows it by now,
  # or not. Only a salted hash of a cookie is kept.
  defp carry(_config, nil, _key), do: nil

  defp carry(config, cookie, key) do
    table = config.table
    session = session_id(config, key)

    case :ets.lookup(table, cookie_id(config, cookie)) do
      [{_cookie, ^session, _at}] ->
        nil

      [{_cookie, earlier, _at}] ->
        cond do
          :ets.lookup(table, {:skip, earlier}) != [] ->
            :skip

          :ets.lookup(table, {:session, session}) != [] ->
            :follow

          true ->
            case :ets.take(table, {:session, earlier}) do
              [{_key, last, last_at, started, steps}] ->
                :ets.insert(table, {{:session, session}, last, last_at, started, steps})
                :follow

              [] ->
                nil
            end
        end

      [] ->
        nil
    end
  end

  # The cookie a response set belongs to the session that set it.
  defp remember(_config, nil, _key, _at), do: :ok

  defp remember(config, cookie, key, at) do
    if room?(config.table),
      do: :ets.insert(config.table, {cookie_id(config, cookie), session_id(config, key), at})

    :ok
  end

  defp cookie_id(config, cookie), do: {:cookie, :erlang.phash2({config.salt, :cookie, cookie})}

  # Sessions it isn't following, and cookies, are only kept to tell what a
  # session was, so they're left out rather than let the table grow past
  # this, which falls back to telling sessions apart by what the app knows
  # them by.
  defp room?(table), do: :ets.info(table, :size) < 3 * @max_sessions

  defp header(conn, name) do
    case List.keyfind(conn.req_headers, name, 0) do
      {_name, value} -> value
      nil -> nil
    end
  end

  defp live_key(metadata, socket) do
    case metadata[:session] do
      %{} = session -> session_key(session)
      _none -> nil
    end || {:transport, socket.transport_pid}
  end

  # The CSRF token is put in a session the first time a page needs it, and a
  # flash message is only there until it's shown, so they're left out, unless
  # the token is all there is.
  defp session_key(session) do
    case Map.drop(session, ["_csrf_token", "phoenix_flash"]) do
      empty when map_size(empty) == 0 ->
        if token = session["_csrf_token"], do: {:csrf, token}

      session ->
        {:session, session}
    end
  end

  defp session_id(config, key), do: :erlang.phash2({config.salt, key})

  defp sampled?(config, key),
    do: :erlang.phash2({config.salt, :sample, key}, 10_000) < config.sample

  defp add(config, key, name, info, at, carried) do
    table = config.table
    session = session_id(config, key)

    case :ets.lookup(table, {:session, session}) do
      # A session followed so far is followed to its end, even under what
      # the app knows it by after a login.
      [{_key, last, last_at, started, steps}] ->
        bump(table, :events, 1)
        :ets.insert_new(table, {{:step, name}, info})
        transition(table, last, name, at - last_at)
        :ets.insert(table, {{:session, session}, name, at, started, steps + 1})

      # The same sessions are in the sample every time, and a session keeps
      # being left out after a login, as its cookie says.
      [] ->
        follow? =
          case carried do
            :follow -> true
            :skip -> false
            nil -> :ets.lookup(table, {:skip, session}) == [] and sampled?(config, key)
          end

        cond do
          not follow? ->
            if room?(table), do: :ets.insert(table, {{:skip, session}, at})

          # A push, an event or a patch needs a join or a page first, so its
          # session started before the recording did. Its start isn't known,
          # nor its length, and visitors walked from it would have no channel
          # or page for their steps, so it's left out, all of it.
          carried == nil and info.kind in ["push", "event", "patch"] ->
            bump(table, :already_going, 1)
            if room?(table), do: :ets.insert(table, {{:skip, session}, at})

          true ->
            bump(table, :events, 1)
            :ets.insert_new(table, {{:step, name}, info})

            if total(table, :active) < @max_sessions do
              bump(table, :sessions, 1)
              bump(table, :active, 1)
              bump(table, {:arrival, div(at - started(table), 60_000)}, 1)
              transition(table, :start, name, nil)
              :ets.insert(table, {{:session, session}, name, at, at, 1})
            else
              bump(table, :ignored, 1)
            end
        end
    end

    :ok
  end

  defp transition(table, from, to, pause) do
    bump(table, {:t, from, to}, 1)
    if is_integer(pause) and pause >= 0, do: bump(table, {:p, from, to, bucket(pause)}, 1)
  end

  defp bucket(0), do: 0
  defp bucket(milliseconds), do: ceil(:math.log(milliseconds) / @bucket)

  defp started(table) do
    [{:started, started}] = :ets.lookup(table, :started)
    started
  end

  # Ends the sessions idle since `before`, or all of them, and forgets the
  # pages of LiveViews that are gone.
  defp close_idle(state, before) do
    table = state.table

    for {{:lv, pid} = key, _route, _session} <- :ets.match_object(table, {{:lv, :_}, :_, :_}),
        not Process.alive?(pid),
        do: :ets.delete(table, key)

    sessions =
      :ets.select(table, [{{{:session, :"$1"}, :"$2", :"$3", :"$4", :"$5"}, [], [:"$_"]}])

    for {{:session, _id} = key, last, last_at, _started, steps} <- sessions,
        before == :all or last_at < before do
      :ets.delete(table, key)
      bump(table, :active, -1)
      bump(table, {:t, last, :end}, 1)
      bump(table, {:length, steps}, 1)
    end

    # What it kept to tell sessions apart goes when they do.
    if before == :all do
      :ets.match_delete(table, {{:skip, :_}, :_})
      :ets.match_delete(table, {{:cookie, :_}, :_, :_})
    else
      :ets.select_delete(table, [{{{:skip, :_}, :"$1"}, [{:<, :"$1", before}], [true]}])
      :ets.select_delete(table, [{{{:cookie, :_}, :_, :"$1"}, [{:<, :"$1", before}], [true]}])
    end

    :ok
  end

  # Every event of the app comes through here at once, so counts are kept
  # in a row per scheduler, as many processes adding to one row wait on
  # each other.
  defp bump(table, key, amount) do
    row = {@shard, key, :erlang.system_info(:scheduler_id)}
    :ets.update_counter(table, row, amount, {row, 0})
  end

  # A lookup per scheduler, as a select on part of a key reads every row.
  defp total(table, key) do
    for scheduler <- 1..:erlang.system_info(:schedulers), reduce: 0 do
      sum ->
        case :ets.lookup(table, {@shard, key, scheduler}) do
          [{_row, value}] -> sum + value
          [] -> sum
        end
    end
  end

  # Adds each count's rows up.
  defp unshard(rows) do
    {counts, others} =
      Enum.reduce(rows, {%{}, []}, fn
        {{@shard, key, _scheduler}, value}, {counts, others} ->
          {Map.update(counts, key, value, &(&1 + value)), others}

        row, {counts, others} ->
          {counts, [row | others]}
      end)

    Map.to_list(counts) ++ others
  end

  defp now, do: System.monotonic_time(:millisecond)
end
