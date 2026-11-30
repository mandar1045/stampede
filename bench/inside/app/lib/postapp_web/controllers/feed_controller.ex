defmodule PostappWeb.FeedController do
  use PostappWeb, :controller

  import Ecto.Query

  alias Postapp.Blog.{Comment, Post}
  alias Postapp.Repo

  # The latest posts, each with its comments. Loads the comments with one
  # query per post: an N+1.
  def index(conn, _params) do
    posts = Repo.all(from p in Post, order_by: [desc: p.id], limit: 20)

    feed =
      for post <- posts do
        comments = Repo.all(from c in Comment, where: c.post_id == ^post.id, order_by: c.id)
        %{id: post.id, title: post.title, comments: Enum.map(comments, & &1.body)}
      end

    json(conn, feed)
  end

  # The same feed, with every post's comments in one query.
  def fixed(conn, _params) do
    posts = Repo.all(from p in Post, order_by: [desc: p.id], limit: 20)
    ids = Enum.map(posts, & &1.id)

    comments =
      Repo.all(from c in Comment, where: c.post_id in ^ids, order_by: c.id)
      |> Enum.group_by(& &1.post_id)

    feed =
      for post <- posts do
        bodies = comments |> Map.get(post.id, []) |> Enum.map(& &1.body)
        %{id: post.id, title: post.title, comments: bodies}
      end

    json(conn, feed)
  end
end
