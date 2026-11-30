defmodule Postapp.Repo do
  use Ecto.Repo,
    otp_app: :postapp,
    adapter: Ecto.Adapters.Postgres
end
