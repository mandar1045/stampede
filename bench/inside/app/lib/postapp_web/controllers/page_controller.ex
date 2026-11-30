defmodule PostappWeb.PageController do
  use PostappWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
