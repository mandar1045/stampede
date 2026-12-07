defmodule Roomapp.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      RoomappWeb.Telemetry,
      {DNSCluster, query: Application.get_env(:roomapp, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Roomapp.PubSub},
      # Start a worker by calling: Roomapp.Worker.start_link(arg)
      # {Roomapp.Worker, arg},
      # Start to serve requests, typically the last entry
      RoomappWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Roomapp.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    RoomappWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
