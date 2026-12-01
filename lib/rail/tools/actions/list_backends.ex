defmodule Rail.Tools.Actions.ListBackends do
  @moduledoc false

  import Ecto.Query

  alias Rail.Repo
  alias Rail.Tools.Schemas.Backend

  def list_backends do
    Repo.all(from b in Backend, order_by: [asc: b.inserted_at, asc: b.id])
  end
end
