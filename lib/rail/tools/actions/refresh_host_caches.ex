defmodule Rail.Tools.Actions.RefreshHostCaches do
  @moduledoc false

  import Ecto.Query
  import Rail.Tools.Utils.HostCacheParams

  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.SandboxHost

  @doc """
  Tells every connected Mac host to build `project`'s cache at the commit its fetched default branch is at, unless it
  has it already. A host that is offline is told when it next says hello. Returns `:ok`.
  """
  def refresh_host_caches(%Project{} = project) do
    with %{} = params <- host_cache_params(project) do
      for id <- Repo.all(from h in SandboxHost, where: h.engine == :mac and is_nil(h.removed_at), select: h.id),
          do: HostSocket.tell(id, "cache", params)
    end

    :ok
  end
end
