# Counts rtA's TCP sockets that are no longer connected, by the process that holds them:
#   elixir --name m@127.0.0.1 --cookie stampede-rt --hidden results/unconnected-sockets.exs
n = :"rtA@127.0.0.1"
true = Node.connect(n)
tcp = for p <- :rpc.call(n, :erlang, :ports, []), :rpc.call(n, :erlang, :port_info, [p, :name]) == {:name, ~c"tcp_inet"}, do: p
dead = Enum.filter(tcp, &(:rpc.call(n, :inet, :peername, [&1]) == {:error, :enotconn}))
IO.puts("#{length(tcp)} TCP sockets, #{length(dead)} not connected, held by:")
for {pid, count} <- dead |> Enum.map(&elem(:rpc.call(n, :erlang, :port_info, [&1, :connected]), 1)) |> Enum.frequencies() |> Enum.sort_by(&(-elem(&1, 1))) do
  name = :rpc.call(n, Process, :info, [pid, :registered_name])
  IO.puts("  #{count}  #{inspect(elem(name || {nil, pid}, 1))}")
end
