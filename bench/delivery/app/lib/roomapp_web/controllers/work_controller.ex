defmodule RoomappWeb.WorkController do
  use RoomappWeb, :controller

  def show(conn, _params), do: json(conn, %{sum: Roomapp.Work.run(Roomapp.Work.n())})
end
