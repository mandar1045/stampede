defmodule Stampede.Reporter.Flame do
  @moduledoc false

  # A flame graph of a profile, as inline SVG, so the report stays one file.
  # The outermost calls are at the top, under the kind of process they ran
  # in, and each function sits under the one that called it, as wide as the
  # share of the work done in it and in what it called. The app's own
  # functions and its dependencies' are colored apart from Erlang's and
  # Elixir's, which is where the time often ends up, but not where it's
  # decided.

  @width 1100
  @row 18
  @gap 1
  # Narrower than this, a box can't be seen, so it isn't drawn.
  @min_width 0.6
  # About how wide a character of the labels is.
  @char 6.4

  def render(%{stacks: [_ | _] = stacks} = profile, title) do
    platform = MapSet.new(Map.get(profile, :platform, []))
    own = Map.get(profile, :own, [])
    # Without the app's own, everything not Erlang's or Elixir's is shown as the app's.
    sets = %{platform: platform, own: if(own == [], do: nil, else: MapSet.new(own))}
    total = stacks |> Enum.map(& &1.count) |> Enum.sum()
    tree = Enum.reduce(stacks, %{}, &insert(&2, &1.frames, &1.count))
    {boxes, depth} = layout(tree, 0, 0.0, @width / total, total, sets, {[], 0})
    height = (depth + 1) * @row

    [
      ~s(<figure class="chart wide flame">\n<figcaption><b>),
      escape(title),
      "</b>",
      ~s(<span><span class="key fk"></span>process</span>),
      if(sets.own,
        do: [
          ~s(<span><span class="key fa"></span>the app</span>),
          ~s(<span><span class="key fd"></span>its dependencies</span>)
        ],
        else: ~s(<span><span class="key fa"></span>the app and its dependencies</span>)
      ),
      ~s(<span><span class="key fp"></span>Erlang and Elixir</span>),
      "</figcaption>\n",
      ~s(<svg viewBox="0 0 #{@width} #{height}" role="img" aria-label="),
      escape(title),
      ~s(">\n),
      Enum.reverse(boxes),
      "</svg>\n</figure>\n"
    ]
  end

  def render(_profile, _title), do: []

  # A tree of maps from each frame to its count and what it called.
  defp insert(tree, [], _count), do: tree

  defp insert(tree, [frame | rest], count) do
    Map.update(tree, frame, {count, insert(%{}, rest, count)}, fn {total, children} ->
      {total + count, insert(children, rest, count)}
    end)
  end

  # Returns the boxes, last drawn first, and how deep the deepest one is.
  defp layout(tree, level, x, scale, total, sets, acc) do
    tree
    |> Enum.sort_by(fn {frame, {count, _children}} -> {-count, frame} end)
    |> Enum.reduce({acc, x}, fn {frame, {count, children}}, {{boxes, depth} = acc, x} ->
      width = count * scale

      if width < @min_width do
        {acc, x + width}
      else
        box = box(frame, level, x, width, count / total, sets)

        acc =
          layout(
            children,
            level + 1,
            x,
            scale,
            total,
            sets,
            {[box | boxes], max(depth, level)}
          )

        {acc, x + width}
      end
    end)
    |> elem(0)
  end

  defp box(frame, level, x, width, share, sets) do
    class =
      cond do
        level == 0 -> "fk"
        MapSet.member?(sets.platform, frame) -> "fp"
        sets.own == nil or MapSet.member?(sets.own, frame) -> "fa"
        true -> "fd"
      end

    y = level * @row
    label = fit(frame, width - 6)

    [
      ~s(<g><title>),
      escape(frame),
      " · ",
      percent(share),
      ~s(</title><rect class="#{class}" x="#{round1(x)}" y="#{y}" width="#{round1(max(width - @gap, 0.5))}" height="#{@row - @gap}" rx="2"/>),
      if(label,
        do: [~s(<text x="#{round1(x + 3)}" y="#{y + 12.5}">), escape(label), "</text>"],
        else: []
      ),
      "</g>\n"
    ]
  end

  defp fit(text, room) do
    chars = trunc(room / @char)

    cond do
      chars < 3 -> nil
      String.length(text) <= chars -> text
      true -> String.slice(text, 0, chars - 1) <> "…"
    end
  end

  defp percent(share) do
    if share >= 0.1,
      do: "#{round(share * 100)}%",
      else: :erlang.float_to_binary(share * 100, decimals: 1) <> "%"
  end

  defp round1(number), do: Float.round(number / 1, 1)

  defp escape(string) do
    for <<char <- string>>, into: "" do
      case char do
        ?& -> "&amp;"
        ?< -> "&lt;"
        ?> -> "&gt;"
        ?" -> "&quot;"
        ?' -> "&#39;"
        char -> <<char>>
      end
    end
  end
end
