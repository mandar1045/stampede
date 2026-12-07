# Times Realtime.DistributedMetrics.info/0 on rtA, the median of 20 calls:
#   elixir --name m@127.0.0.1 --cookie stampede-rt --hidden results/distributed-metrics.exs LABEL
n = :"rtA@127.0.0.1"
true = Node.connect(n)
time = fn m, f, a ->
  us = for(_ <- 1..20, do: :rpc.call(n, :timer, :tc, [m, f, a]) |> elem(0)) |> Enum.sort() |> Enum.at(10)
  Float.round(us / 1000, 3)
end
ports = :rpc.call(n, :erlang, :system_info, [:port_count])
IO.puts("#{hd(System.argv())}: #{ports} ports, DistributedMetrics.info/0 #{time.(Realtime.DistributedMetrics, :info, [])} ms a call (median of 20), system_info(:dist_ctrl) #{time.(:erlang, :system_info, [:dist_ctrl])} ms")
