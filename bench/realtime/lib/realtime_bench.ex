defmodule RealtimeBench do
  @moduledoc """
  Connects to a local Supabase Realtime cluster of two dev nodes, rtA on port
  4000 and rtB on 4001, with a tenant called `stampede`.

  Odd VUs connect to rtA and even ones to rtB, so every channel has users on
  both nodes, and every broadcast has to cross the cluster to reach half of
  them. Frames are JSON, so the delivery check's marker rides at the top of
  each broadcast's payload, where Realtime passes it on untouched.
  """

  def connect(vu, opts \\ []) do
    port = Enum.at(ports(), rem(vu.id, length(ports())))
    url = "ws://#{tenant()}.localhost:#{port}/socket"
    Stampede.Channels.connect(url, Keyword.merge([params: %{apikey: token()}], opts))
  end

  def join(socket, channel, config) do
    Stampede.Channels.join(socket, "realtime:" <> channel, %{
      config: config,
      access_token: token()
    })
  end

  @doc """
  A user in a group chat of `room_size`: joins its room with `self: true`,
  then sends a tracked broadcast every 1 to 2 seconds that everyone in the
  room hears, and waits for its own to come back.

  Like `realtime-js`, it joins again a second after its channel crashes, and
  connects again when its connection drops, which ends the iteration.
  """
  def chat(vu, room_size) do
    room = "room-#{div(vu.id - 1, room_size)}"

    {:ok, socket} = connect(vu, keep: &(&1["payload"]["from"] == vu.id))
    {:ok, _reply} = join(socket, room, %{broadcast: %{self: true}})
    talk(socket, room, vu.id, 0)
  end

  defp talk(socket, room, id, count) do
    Process.sleep(Enum.random(1_000..2_000))
    topic = "realtime:" <> room
    message = %{type: "broadcast", event: "shout", payload: %{from: id, n: count}}
    match = &(&1["payload"]["from"] == id and &1["payload"]["n"] == count)

    with :ok <- Stampede.Channels.cast(socket, topic, "broadcast", message, track: true),
         {:ok, _message} <-
           Stampede.Channels.await(socket, topic, "broadcast", match: match, timeout: 10_000) do
      talk(socket, room, id, count + 1)
    else
      {:error, reason} when reason in [:channel_crashed, :channel_closed] ->
        Process.sleep(1_000)
        {:ok, _reply} = join(socket, room, %{broadcast: %{self: true}})
        talk(socket, room, id, count + 1)

      # The connection dropped, or was already gone.
      {:error, {:closed, _reason}} ->
        :ok

      {:error, :closed} ->
        :ok
    end
  end

  def env(name, default), do: name |> System.get_env("#{default}") |> String.to_integer()

  # A JWT signed with the tenant's secret, like the one an anonymous user has.
  def token do
    header = encode(%{alg: "HS256", typ: "JWT"})
    claims = encode(%{role: "anon", iss: "stampede", exp: System.os_time(:second) + 21_600})
    secret = System.get_env("JWT_SECRET", "dev")
    signature = :crypto.mac(:hmac, :sha256, secret, header <> "." <> claims)
    header <> "." <> claims <> "." <> Base.url_encode64(signature, padding: false)
  end

  defp ports do
    "PORTS" |> System.get_env("4000,4001") |> String.split(",") |> Enum.map(&String.to_integer/1)
  end

  defp tenant, do: System.get_env("TENANT", "stampede")
  defp encode(map), do: map |> JSON.encode!() |> Base.url_encode64(padding: false)
end
