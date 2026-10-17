defmodule TursoEx.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([TursoEx.DatabaseOwner],
      strategy: :one_for_one,
      name: TursoEx.Supervisor
    )
  end
end
