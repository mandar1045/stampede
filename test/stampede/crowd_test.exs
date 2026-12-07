defmodule Stampede.CrowdTest do
  # The recorder follows every Phoenix event on this node, which runs the
  # test app, so no other test may run alongside.
  use ExUnit.Case, async: false

  alias Stampede.Crowd
  alias Stampede.Probe.Crowd, as: Recorder

  @moduletag :tmp_dir

  # A request as the router's telemetry sends it, from a session.
  defp request(session, route) do
    conn = %{
      method: "GET",
      private: %{plug_session: %{"user" => session}},
      req_cookies: %{},
      req_headers: [],
      remote_ip: {127, 0, 0, 1}
    }

    :telemetry.execute([:phoenix, :router_dispatch, :stop], %{duration: 0}, %{
      conn: conn,
      route: route,
      plug: Some.Controller
    })
  end

  defp record(fun, opts \\ []) do
    {:ok, recorder} =
      Recorder.start(self(), 60_000, Keyword.get(opts, :per_10_000, 10_000), 60_000)

    fun.()
    {:ok, rows} = Recorder.stop(recorder)
    Crowd.model(rows, Keyword.get(opts, :sample, 1.0), Keyword.get(opts, :duration, 60_000))
  end

  defp transitions(model, from) do
    rows = if from == "start", do: model["start"], else: model["transitions"][from]
    Map.new(rows, &{&1["to"], &1["count"]})
  end

  test "builds a model of which step follows which, and how sessions end" do
    model =
      record(fn ->
        for session <- 1..3 do
          request(session, "/")
          request(session, "/posts/:id")
        end

        request(4, "/")
        request(4, "/about")
      end)

    assert model["sessions"] == 4
    assert model["events"] == 8
    assert transitions(model, "start") == %{"GET /" => 4}
    assert transitions(model, "GET /") == %{"GET /posts/:id" => 3, "GET /about" => 1}
    assert transitions(model, "GET /posts/:id") == %{"end" => 3}
    assert [%{"to" => "GET /posts/:id", "p" => 0.75} | _] = model["transitions"]["GET /"]

    assert model["steps"]["GET /posts/:id"] == %{
             "kind" => "http",
             "method" => "GET",
             "route" => "/posts/:id"
           }

    assert model["lengths"] == %{"p50" => 2, "p90" => 2, "p99" => 2, "max" => 2}
    assert model["step_cost_us"] > 0 and model["step_cost_us"] < 100
  end

  test "leaves out sessions that started before the recording, as their start isn't known" do
    url = Stampede.TestEndpoint.socket_url()
    {:ok, early} = Stampede.Channels.connect(url)
    {:ok, _reply} = Stampede.Channels.join(early, "room:lobby")

    model =
      record(fn ->
        {:ok, _reply} = Stampede.Channels.push(early, "room:lobby", "ping")
        {:ok, late} = Stampede.Channels.connect(url)
        {:ok, _reply} = Stampede.Channels.join(late, "room:lobby")
        {:ok, _reply} = Stampede.Channels.push(late, "room:lobby", "ping")
        {:ok, _reply} = Stampede.Channels.push(early, "room:lobby", "ping")
        Stampede.Channels.close(late)
      end)

    Stampede.Channels.close(early)

    assert model["sessions"] == 1
    assert model["already_going"] == 1
    assert transitions(model, "start") == %{"join room:*" => 1}
    assert transitions(model, "join room:*") == %{"push room:* ping" => 1}
    assert model["events"] == 2
  end

  test "keeps the pauses before each step" do
    model =
      record(fn ->
        for session <- 1..4 do
          request(session, "/")
          Process.sleep(200)
          request(session, "/next")
        end
      end)

    [%{"pause" => [p10, _p25, p50, _p75, p90]}] = model["transitions"]["GET /"]
    # Buckets are 10% apart.
    assert p50 >= 180 and p50 <= 240
    assert p10 <= p50 and p50 <= p90
  end

  test "follows the same share of sessions, all their steps or none" do
    model =
      record(
        fn ->
          for session <- 1..2_000 do
            request(session, "/")
            request(session, "/next")
          end
        end,
        per_10_000: 1_000,
        sample: 0.1
      )

    assert model["sessions"] > 120 and model["sessions"] < 280
    assert transitions(model, "GET /") == %{"GET /next" => model["sessions"]}
    assert_in_delta model["rate"], 2_000 / 60, 2_000 / 60 * 0.4
  end

  test "detaches, and keeps nothing, when it's done" do
    {:ok, recorder} = Recorder.start(self(), 60_000, 10_000, 60_000)
    request(1, "/")
    {:ok, _rows} = Recorder.stop(recorder)

    refute Process.alive?(recorder)
    handlers = :telemetry.list_handlers([:phoenix, :router_dispatch, :stop])
    refute Enum.any?(handlers, &match?({Recorder, _pid}, &1.id))
  end

  test "stops by itself when its time is up, or its owner goes away" do
    owner = spawn(fn -> Process.sleep(:infinity) end)
    {:ok, recorder} = Recorder.start(owner, 60_000, 10_000, 60_000)
    Process.exit(owner, :kill)
    Process.sleep(100)
    refute Process.alive?(recorder)

    {:ok, recorder} = Recorder.start(self(), 50, 10_000, 60_000)
    Process.sleep(150)
    handlers = :telemetry.list_handlers([:phoenix, :router_dispatch, :stop])
    refute Enum.any?(handlers, &match?({Recorder, ^recorder}, &1.id))
    {:ok, _rows} = Recorder.stop(recorder)
  end

  # L2: crowds walked from a known model, recorded, give the model back.
  @model %{
    "start" => [{"/a", 0.7}, {"/b", 0.3}],
    "/a" => [{"/b", 0.5}, {"/c", 0.3}, {"end", 0.2}],
    "/b" => [{"/a", 0.4}, {"/c", 0.4}, {"end", 0.2}],
    "/c" => [{"/a", 0.2}, {"end", 0.8}]
  }

  test "gives back the model a crowd was walked from" do
    p_values =
      for seed <- 1..20 do
        :rand.seed(:exsss, {seed, seed, seed})

        model =
          record(fn ->
            for session <- 1..1_500, do: walk_known(session, "start")
          end)

        # One chi-square over every step's next steps.
        {statistic, freedom} =
          for {from, expected} <- @model, reduce: {0.0, 0} do
            {statistic, freedom} ->
              observed = transitions(model, if(from == "start", do: "start", else: "GET #{from}"))
              total = observed |> Map.values() |> Enum.sum()

              part =
                for {to, p} <- expected do
                  name = if to == "end", do: "end", else: "GET #{to}"
                  (Map.get(observed, name, 0) - total * p) ** 2 / (total * p)
                end

              {statistic + Enum.sum(part), freedom + length(expected) - 1}
          end

        survival(statistic, freedom)
      end

    # At 1%, one seed in a hundred fails by chance, and these are fixed.
    assert Enum.count(p_values, &(&1 < 0.01)) <= 1, inspect(p_values)
  end

  defp walk_known(session, from) do
    roll = :rand.uniform()

    next =
      @model[from]
      |> Enum.reduce_while(0.0, fn {to, p}, sum ->
        if roll <= sum + p, do: {:halt, to}, else: {:cont, sum + p}
      end)

    case next do
      "end" ->
        :ok

      route ->
        request(session, route)
        walk_known(session, route)
    end
  end

  # The chance of a chi-square this big or bigger, by Wilson and Hilferty's
  # approximation.
  defp survival(statistic, freedom) do
    z =
      ((statistic / freedom) ** (1 / 3) - (1 - 2 / (9 * freedom))) / :math.sqrt(2 / (9 * freedom))

    0.5 * (1 - :math.erf(z / :math.sqrt(2)))
  end

  test "walks a model, step after step, as often as recorded" do
    model =
      Crowd.prepare(%{
        "start" => [%{"to" => "a", "p" => 1.0}],
        "transitions" => %{
          "a" => [
            %{"to" => "b", "p" => 0.5, "pause" => [1, 1, 1, 1, 1]},
            %{"to" => "end", "p" => 0.5}
          ],
          "b" => [%{"to" => "end", "p" => 1.0}]
        },
        "lengths" => %{"max" => 2}
      })

    walks = for _ <- 1..2_000, do: Crowd.walk(model, [], &[&1 | &2]) |> Enum.reverse()
    frequencies = Enum.frequencies(walks)
    assert Map.keys(frequencies) |> Enum.sort() == [["a"], ["a", "b"]]
    assert_in_delta frequencies[["a", "b"]] / 2_000, 0.5, 0.05
  end

  # L3: a scripted crowd on the test app, recorded, written as a scenario,
  # and run again.
  defmodule Visiting do
    use Stampede.Scenario

    @impl true
    def run(vu) do
      Stampede.HTTP.clear_cookies()
      name = "visitor-#{vu.id}-#{vu.iteration}"
      url = &Stampede.TestEndpoint.page_url/1
      {:ok, _response} = Stampede.HTTP.get(url.("/sign-in/#{name}"), cookies: true)
      Stampede.increment("did.sign_in")
      Process.sleep(50)
      {:ok, _response} = Stampede.HTTP.get(url.("/plain"), cookies: true)
      Stampede.increment("did.plain")
      Process.sleep(50)
      {:ok, view} = Stampede.LiveView.connect(url.("/counter"), cookies: true)
      Stampede.increment("did.counter")

      for _ <- 1..rem(vu.iteration, 3)//1 do
        Process.sleep(30)
        {:ok, _reply} = Stampede.LiveView.click(view, "inc")
        Stampede.increment("did.inc")
      end

      :ok = Stampede.LiveView.close(view)
    end
  end

  # A login, as phx.gen.auth does it: the session is a new one, with a flash
  # in it until the next page shows it.
  defmodule LoggingIn do
    use Stampede.Scenario

    @impl true
    def run(vu) do
      Stampede.HTTP.clear_cookies()
      url = &Stampede.TestEndpoint.page_url/1

      {:ok, %{status: 302}} =
        Stampede.HTTP.get(url.("/sign-in/guest-#{vu.id}-#{vu.iteration}"), cookies: true)

      Process.sleep(30)

      {:ok, %{status: 302}} =
        Stampede.HTTP.get(url.("/switch/user-#{vu.id}-#{vu.iteration}"), cookies: true)

      Process.sleep(30)
      {:ok, %{status: 200}} = Stampede.HTTP.get(url.("/plain"), cookies: true)
      Process.sleep(30)
      {:ok, view} = Stampede.LiveView.connect(url.("/counter"), cookies: true)
      :ok = Stampede.LiveView.close(view)
      Stampede.increment("did.visit")
    end
  end

  test "follows a visitor through a login that starts a new session" do
    recording = Task.async(fn -> Crowd.record(node(), for: 3_000, sample: 1.0, idle: 300) end)
    Process.sleep(200)
    result = Stampede.run(LoggingIn, vus: 3, duration: 2_500, graceful_stop: 5_000)
    model = Task.await(recording, 10_000)
    visits = result.metrics["did.visit"].count

    assert model["sessions"] == visits
    assert transitions(model, "start") == %{"GET /sign-in/:name" => visits}
    assert transitions(model, "GET /sign-in/:name") == %{"GET /switch/:name" => visits}
    assert transitions(model, "GET /switch/:name") == %{"GET /plain" => visits}
    assert transitions(model, "GET /plain") == %{"live /counter" => visits}
  end

  test "follows a sampled visitor all the way through a login, or not at all" do
    recording = Task.async(fn -> Crowd.record(node(), for: 3_000, sample: 0.5, idle: 300) end)
    Process.sleep(200)
    result = Stampede.run(LoggingIn, vus: 4, duration: 2_500, graceful_stop: 5_000)
    model = Task.await(recording, 10_000)
    visits = result.metrics["did.visit"].count
    followed = model["sessions"]

    assert followed > visits * 0.2 and followed < visits * 0.8
    assert transitions(model, "start") == %{"GET /sign-in/:name" => followed}
    assert transitions(model, "GET /sign-in/:name") == %{"GET /switch/:name" => followed}
    assert transitions(model, "GET /switch/:name") == %{"GET /plain" => followed}
    assert transitions(model, "GET /plain") == %{"live /counter" => followed}
  end

  test "records a crowd on the app, and writes a scenario that walks it", %{tmp_dir: dir} do
    recording = Task.async(fn -> Crowd.record(node(), for: 3_500, sample: 1.0, idle: 300) end)
    Process.sleep(200)
    result = Stampede.run(Visiting, vus: 4, duration: 3_000, graceful_stop: 5_000)
    model = Task.await(recording, 10_000)
    count = fn name -> result.metrics[name].count end

    steps = [
      "GET /sign-in/:name",
      "GET /plain",
      "live /counter",
      "event Stampede.TestCounterLive inc"
    ]

    assert Enum.all?(steps, &Map.has_key?(model["steps"], &1)), inspect(Map.keys(model["steps"]))

    # L9: what the VUs did, counted by them, against what was recorded.
    assert model["sessions"] == count.("did.sign_in")
    assert transitions(model, "start") == %{"GET /sign-in/:name" => count.("did.sign_in")}
    assert transitions(model, "GET /sign-in/:name") == %{"GET /plain" => count.("did.plain")}
    assert transitions(model, "GET /plain") == %{"live /counter" => count.("did.counter")}

    into_inc =
      for {_from, nexts} <- model["transitions"],
          %{"to" => "event Stampede.TestCounterLive inc", "count" => count} <- nexts,
          reduce: 0,
          do: (sum -> sum + count)

    assert into_inc == count.("did.inc")

    # Nothing a visitor typed or was is in it.
    json = JSON.encode!(model)
    refute json =~ "visitor-"
    refute json =~ "127.0.0.1"

    model_path = Path.join(dir, "crowd.json")
    File.write!(model_path, json)
    base = String.trim_trailing(Stampede.TestEndpoint.page_url(""), "/")

    source =
      Crowd.to_scenario(model, Stampede.CrowdTest.Generated, "crowd.json",
        base_url: base,
        scale: 2
      )

    assert source =~ ~s|defp step("GET /sign-in/:name", state) do|
    assert source =~ ~s|Stampede.LiveView.click(view, "inc")|
    assert source =~ ~s|defp value("name")|

    scenario_path = Path.join(dir, "crowd.exs")
    File.write!(scenario_path, source)
    [{generated, _binary}] = Code.compile_file(scenario_path)

    assert [rate: rate, duration: _duration, max_vus: _max] = generated.options()
    assert_in_delta rate, model["rate"] * 2, 0.01

    replay = Stampede.run(generated, rate: 4, duration: 1_500, graceful_stop: 5_000)
    assert replay.errors == []
    assert replay.metrics["http.request"].count > 0
    assert replay.metrics["live.join"].count > 0
  end

  test "writes a scenario for channels alone that compiles without warnings" do
    model = %{
      "rate" => 2.5,
      "sessions" => 10,
      "seconds" => 40,
      "sample" => 0.1,
      "start" => [%{"to" => "join realtime:*", "p" => 1.0, "count" => 10}],
      "transitions" => %{
        "join realtime:*" => [%{"to" => "push realtime:* broadcast", "p" => 1.0, "count" => 10}],
        "push realtime:* broadcast" => [%{"to" => "end", "p" => 1.0, "count" => 10}]
      },
      "lengths" => %{"p50" => 2, "p90" => 2, "p99" => 2, "max" => 2},
      "steps" => %{
        "join realtime:*" => %{"kind" => "join", "path" => "/socket", "topic" => "realtime:*"},
        "push realtime:* broadcast" => %{
          "kind" => "push",
          "topic" => "realtime:*",
          "event" => "broadcast",
          "params" => %{"type" => "string", "payload" => %{"n" => "number"}}
        }
      }
    }

    source =
      Crowd.to_scenario(model, Stampede.CrowdTest.Channels, "crowd.json",
        base_url: "http://localhost:4000",
        scale: 1
      )

    assert source =~ ~s|@socket "ws://localhost:4000"|
    refute source =~ "@base"

    warnings =
      ExUnit.CaptureIO.capture_io(:stderr, fn -> Code.compile_string(source, "crowd.exs") end)

    assert warnings == ""
  end
end
