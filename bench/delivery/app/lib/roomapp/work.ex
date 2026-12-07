defmodule Roomapp.Work do
  # CPU work of a known size for the planted regression: hashes n terms.
  # WORK_N sets n for the endpoint, so the same build can stand for a commit
  # before and after a change.
  def n, do: String.to_integer(System.get_env("WORK_N", "20000"))

  def run(n), do: Enum.reduce(1..n, 0, fn i, acc -> acc + :erlang.phash2({i, acc}) end)
end
