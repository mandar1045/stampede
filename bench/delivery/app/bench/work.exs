# The planted regression, measured by Benchee on the function alone.
suite =
  Benchee.run(
    %{
      "before (n=20000)" => fn -> Roomapp.Work.run(20_000) end,
      "after (n=26000)" => fn -> Roomapp.Work.run(26_000) end,
      "after (n=60000)" => fn -> Roomapp.Work.run(60_000) end
    },
    time: String.to_integer(System.get_env("TIME_S", "10")),
    warmup: 2,
    formatters: [],
    # PACE_MS pauses before each call, untimed, like requests that come 50
    # a second instead of one after another.
    before_each: fn input ->
      Process.sleep(String.to_integer(System.get_env("PACE_MS", "0")))
      input
    end
  )

for scenario <- Enum.sort_by(suite.scenarios, & &1.name, :desc) do
  stats = scenario.run_time_data.statistics
  ms = &Float.round(&1 / 1_000_000, 3)

  IO.puts(
    "#{scenario.name}: median #{ms.(stats.median)}ms, p99 #{ms.(stats.percentiles[99])}ms, " <>
      "samples #{stats.sample_size}"
  )
end
