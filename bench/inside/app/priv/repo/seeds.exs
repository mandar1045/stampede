alias Postapp.Repo

now = DateTime.utc_now() |> DateTime.truncate(:second)

posts =
  for n <- 1..500 do
    %{title: "Post #{n}", body: String.duplicate("words ", 50), inserted_at: now, updated_at: now}
  end

{_count, ids} = Repo.insert_all("posts", posts, returning: [:id])

comments =
  for %{id: id} <- ids, n <- 1..10 do
    %{body: "Comment #{n} on #{id}", post_id: id, inserted_at: now, updated_at: now}
  end

comments |> Enum.chunk_every(1_000) |> Enum.each(&Repo.insert_all("comments", &1))
