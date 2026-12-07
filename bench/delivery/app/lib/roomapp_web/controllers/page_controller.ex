defmodule RoomappWeb.PageController do
  use RoomappWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
