defmodule Stampede.DeliveryTest do
  use ExUnit.Case, async: true

  alias Stampede.Delivery

  # Feeds seqs through `observe/2` and adds up the counters, with `:drop`
  # standing for a dropped connection between two messages.
  defp feed(events, heard \\ nil) do
    Enum.reduce(events, {heard, %{}}, fn
      :drop, {nil, totals} ->
        {nil, totals}

      :drop, {heard, totals} ->
        {put_elem(heard, 3, true), totals}

      seq, {heard, totals} ->
        {heard, counts} = Delivery.observe(heard, seq)

        totals =
          Enum.reduce(counts, totals, fn {name, amount}, totals ->
            Map.update(totals, name, amount, &(&1 + amount))
          end)

        {heard, totals}
    end)
  end

  defp totals(events), do: events |> feed() |> elem(1)

  defp count(totals, name), do: Map.get(totals, "delivery." <> name, 0)

  describe "stamp/3 and marker/1" do
    test "count per topic, and only move on in the sender that is returned" do
      sender = Delivery.new_sender()
      {payload, sender} = Delivery.stamp(sender, "room:a", %{body: "hi"})
      {_payload, sender} = Delivery.stamp(sender, "room:a", %{})
      {other, _sender} = Delivery.stamp(sender, "room:b", %{})

      assert %{:body => "hi", "_stampede" => [id, 1, sent_at]} = payload
      assert id == sender.id and is_integer(sent_at)
      assert {:ok, ^id, 1, ^sent_at} = Delivery.marker(payload)
      assert {:ok, ^id, 1, _sent_at} = Delivery.marker(other)
      assert sender.seqs == %{"room:a" => 2}
    end

    test "sender ids stay within what JSON numbers hold exactly in any language" do
      for _ <- 1..1_000, do: assert(Delivery.new_sender().id <= 9_007_199_254_740_991)
    end

    test "ignore payloads without a valid marker" do
      for payload <- [%{}, {:binary, "x"}, %{"_stampede" => "x"}, %{"_stampede" => [1, 0, 1]}] do
        assert Delivery.marker(payload) == :error
      end
    end
  end

  describe "stamp_stream/3, scan/1 and string markers" do
    test "each stream has an id of its own and counts from 1" do
      sender = Delivery.new_sender()
      {a1, sender} = Delivery.stamp_stream(sender, "room:a", %{"body" => "hi"})
      {a2, sender} = Delivery.stamp_stream(sender, "room:a", %{})
      {b1, sender} = Delivery.stamp_stream(sender, "room:b", %{})

      assert {:ok, a, 1, _} = Delivery.marker(a1)
      assert {:ok, ^a, 2, _} = Delivery.marker(a2)
      assert {:ok, b, 1, _} = Delivery.marker(b1)
      assert a != b and a != sender.id and b <= 9_007_199_254_740_991
      assert a1["body"] == "hi"
      assert sender.seqs == %{}
    end

    test "a form's encoded fields get the marker as _stampede[] fields" do
      sender = Delivery.new_sender()
      {fields, sender} = Delivery.stamp_stream(sender, "default", "body=hi+there")
      {only, _sender} = Delivery.stamp_stream(sender, "default", "")

      params = Plug.Conn.Query.decode(fields)
      assert params["body"] == "hi there"
      assert {:ok, id, 1, _} = Delivery.marker(params)
      assert {:ok, ^id, 2, _} = only |> Plug.Conn.Query.decode() |> Delivery.marker()
    end

    test "a marker of strings counts, unless they aren't whole numbers" do
      assert Delivery.marker(%{"_stampede" => ["12", "3", "45"]}) == {:ok, 12, 3, 45}

      for marker <- [["12", "0", "45"], ["1.5", "3", "45"], ["a", "3", "45"], ["1", "2"]] do
        assert Delivery.marker(%{"_stampede" => marker}) == :error
      end
    end

    test "stream payloads must be maps or encoded forms" do
      assert_raise ArgumentError, ~r/needs a map payload/, fn ->
        Delivery.stamp_stream(Delivery.new_sender(), "default", [1, 2])
      end
    end

    test "scan finds markers anywhere in raw JSON, and nothing in other text" do
      sender = Delivery.new_sender()
      {payload, sender} = Delivery.stamp_stream(sender, "default", %{"body" => "hi"})
      {second, _sender} = Delivery.stamp_stream(sender, "default", %{})
      [id, 1, sent_at] = payload["_stampede"]

      nested = JSON.encode!(%{"type" => "msg", "data" => payload})
      assert Delivery.scan(nested) == [{id, 1, sent_at}]

      batch = JSON.encode!([payload, second])
      assert [{^id, 1, _}, {^id, 2, _}] = Delivery.scan(batch)

      spaced = ~s({"_stampede" : [ #{id} , 7 , "#{sent_at}" ]})
      assert Delivery.scan(spaced) == [{id, 7, sent_at}]

      bad = [
        "",
        "hello",
        ~s({"_stampede": "x"}),
        ~s({"_stampede": [1, 0, 2]}),
        ~s({"_stampede": [-1, 2, 3]}),
        ~s({"_stampede": ["1, 2, 3]}),
        ~s({"_stampede": [1, 2]}),
        ~s({"_stampede": [1, 2, 3, 4]}),
        ~s({"_stampede": [1.5, 2, 3]}),
        ~s({"_stampede"),
        ~s("_stampede" is a key)
      ]

      for text <- bad, do: assert(Delivery.scan(text) == [], "expected nothing in #{text}")

      # Random JSON with markers at random depths: scan finds exactly them.
      seed = :rand.uniform(1_000_000)
      :rand.seed(:exsss, {seed, seed, seed})

      for _case <- 1..String.to_integer(System.get_env("STAMPEDE_MODEL_CASES", "1000")) do
        markers = for _ <- 0..:rand.uniform(4)//1, do: random_marker()
        json = markers |> Enum.reduce(random_json(3), &bury(&2, &1)) |> JSON.encode!()

        assert Enum.sort(Delivery.scan(json)) == Enum.sort(markers),
               "seed #{seed}: #{json}"
      end

      # A broken marker doesn't hide a good one after it.
      assert Delivery.scan(~s([{"_stampede": [1]}, {"_stampede": [5, 6, 7]}])) == [{5, 6, 7}]
    end
  end

  defp random_marker do
    {:rand.uniform(9_007_199_254_740_991), :rand.uniform(100_000),
     1_700_000_000_000_000 + :rand.uniform(1_000_000_000)}
  end

  defp random_json(0), do: Enum.random(["x", 1, 2.5, nil, true, "_stampede", "[1, 2, 3]"])

  defp random_json(depth) do
    case :rand.uniform(3) do
      1 -> for i <- 1..:rand.uniform(3), into: %{}, do: {"k#{i}", random_json(depth - 1)}
      2 -> for _ <- 1..:rand.uniform(3), do: random_json(depth - 1)
      3 -> random_json(0)
    end
  end

  # Puts a marker somewhere inside `json`, as a map of its own when there is
  # no map to put it in on the way down. Markers as strings or numbers, at
  # random, as forms and JSON send them.
  defp bury(json, {sender, seq, sent_at}) do
    marker =
      if :rand.uniform(2) == 1,
        do: [sender, seq, sent_at],
        else: Enum.map([sender, seq, sent_at], &Integer.to_string/1)

    put_somewhere(json, marker)
  end

  defp put_somewhere(map, marker) when is_map(map) and not is_map_key(map, "_stampede") do
    if map_size(map) == 0 or :rand.uniform(2) == 1 do
      Map.put(map, "_stampede", marker)
    else
      {key, value} = Enum.random(map)
      Map.put(map, key, put_somewhere(value, marker))
    end
  end

  defp put_somewhere([_ | _] = list, marker) do
    index = :rand.uniform(length(list)) - 1
    List.update_at(list, index, &put_somewhere(&1, marker))
  end

  defp put_somewhere(other, marker), do: [other, %{"_stampede" => marker}]

  describe "observe/2" do
    test "messages in order are only received" do
      assert totals([1, 2, 3]) == %{"delivery.received" => 3}
    end

    test "counting starts at the first message heard from a sender" do
      assert totals([40, 41]) == %{"delivery.received" => 2}
    end

    test "a gap counts as lost" do
      totals = totals([1, 2, 6])
      assert count(totals, "received") == 3
      assert count(totals, "lost") == 3
    end

    test "a late message from a gap is reordered and taken back off lost" do
      totals = totals([1, 3, 2])
      assert count(totals, "lost") == 0
      assert count(totals, "reordered") == 1
    end

    test "late messages split a gap, from either end or the middle" do
      totals = totals([1, 10, 5, 2, 9, 3])
      assert count(totals, "lost") == 4
      assert count(totals, "reordered") == 4
    end

    test "a message older than the first one heard is reordered, and nothing is taken back" do
      totals = totals([3, 4, 1, 2])
      assert count(totals, "reordered") == 2
      assert count(totals, "lost") == 0
      assert count(totals, "duplicates") == 0
    end

    test "a message heard before is a duplicate" do
      totals = totals([1, 2, 2, 1, 4, 3, 3])
      assert count(totals, "duplicates") == 3
      assert count(totals, "reordered") == 1
      assert count(totals, "lost") == 0
    end

    test "a gap across a dropped connection counts as missed, and only the first one" do
      totals = totals([1, 2, :drop, 5, 8])
      assert count(totals, "missed") == 2
      assert count(totals, "lost") == 2
    end

    test "no gap after a drop counts nothing" do
      assert totals([1, :drop, 2]) == %{"delivery.received" => 2}
    end

    test "a late message from a missed gap is taken back off missed" do
      totals = totals([1, :drop, 4, 2])
      assert count(totals, "missed") == 1
      assert count(totals, "reordered") == 1
    end

    test "keeps at most 32 gaps, and later messages from older ones count as duplicates" do
      events = Enum.map(0..40, &(&1 * 2 + 1))
      {heard, totals} = feed(events)

      assert length(Delivery.gaps(heard)) == 32
      assert count(totals, "lost") == 40

      {_heard, totals} = feed([2], heard)
      assert count(totals, "duplicates") == 1
    end
  end

  describe "a random model" do
    # A plain reference: everything seen in a set, the truth known.
    defp reference(events) do
      init = %{
        seen: MapSet.new(),
        min: nil,
        max: nil,
        resumed?: false,
        gap_kinds: %{},
        totals: %{}
      }

      Enum.reduce(events, init, fn
        :drop, model ->
          %{model | resumed?: true}

        seq, model ->
          add = fn model, name, n -> update_in(model.totals[name], &((&1 || 0) + n)) end
          model = add.(model, "received", 1)

          cond do
            MapSet.member?(model.seen, seq) ->
              add.(model, "duplicates", 1)

            model.max == nil ->
              %{model | min: seq, max: seq, resumed?: false, seen: MapSet.put(model.seen, seq)}

            seq == model.max + 1 ->
              %{model | max: seq, resumed?: false, seen: MapSet.put(model.seen, seq)}

            seq < model.min ->
              kinds =
                Enum.reduce(
                  (seq + 1)..(model.min - 1)//1,
                  model.gap_kinds,
                  &Map.put(&2, &1, "early")
                )

              model
              |> add.("reordered", 1)
              |> Map.merge(%{min: seq, seen: MapSet.put(model.seen, seq), gap_kinds: kinds})

            seq > model.max ->
              kind = if model.resumed?, do: "missed", else: "lost"

              %{
                add.(model, kind, seq - model.max - 1)
                | max: seq,
                  resumed?: false,
                  seen: MapSet.put(model.seen, seq)
              }

            true ->
              # Late: which gap it belonged to decides what it's taken off.
              kind = model.gap_kinds[seq]

              model = add.(model, "reordered", 1)
              model = if kind == "early", do: model, else: add.(model, kind, -1)
              Map.update!(model, :seen, &MapSet.put(&1, seq))
          end
          |> remember_gap_kinds(model, seq)
      end)
    end

    # Which kind each unseen seq below the max got, as its gap was opened.
    defp remember_gap_kinds(new, old, seq) do
      kinds = new.gap_kinds

      kinds =
        if old.max != nil and seq > old.max + 1 do
          kind = if old.resumed?, do: "missed", else: "lost"
          Enum.reduce((old.max + 1)..(seq - 1), kinds, &Map.put(&2, &1, kind))
        else
          kinds
        end

      Map.put(new, :gap_kinds, kinds)
    end

    # A stream of up to 300 messages from one sender: some dropped, some
    # repeated, some swapped with a neighbour, and a few connection drops.
    defp random_stream(seed) do
      :rand.seed(:exsss, {seed, seed * 7 + 1, seed * 13 + 5})
      n = :rand.uniform(300)

      1..n
      |> Enum.flat_map(fn seq ->
        cond do
          :rand.uniform() < 0.05 -> []
          :rand.uniform() < 0.03 -> [seq, seq]
          :rand.uniform() < 0.02 -> [:drop, seq]
          true -> [seq]
        end
      end)
      |> swap_some()
    end

    defp swap_some([a, b | rest]) when is_integer(a) and is_integer(b) do
      if :rand.uniform() < 0.05, do: [b, a | swap_some(rest)], else: [a | swap_some([b | rest])]
    end

    defp swap_some([a | rest]), do: [a | swap_some(rest)]
    defp swap_some([]), do: []

    @cases String.to_integer(System.get_env("STAMPEDE_MODEL_CASES", "2000"))

    test "counts exactly what a reference that knows the truth counts" do
      for seed <- 1..@cases do
        events = random_stream(seed)
        expected = reference(events).totals
        actual = Map.new(totals(events), fn {"delivery." <> name, n} -> {name, n} end)

        drop_zeros = &Map.reject(&1, fn {_name, n} -> n == 0 end)

        assert drop_zeros.(actual) == drop_zeros.(expected),
               "seed #{seed}: #{inspect(events, limit: :infinity)}"
      end
    end

    test "what is left lost or missed is what never arrived between the first and the highest" do
      for seed <- 1..@cases do
        events = random_stream(seed)
        seqs = Enum.filter(events, &is_integer/1)
        totals = totals(events)

        never =
          case seqs do
            [] -> MapSet.new()
            [first | _] -> MapSet.difference(MapSet.new(first..Enum.max(seqs)), MapSet.new(seqs))
          end

        assert count(totals, "lost") + count(totals, "missed") == MapSet.size(never),
               "seed #{seed}"
      end
    end
  end
end
