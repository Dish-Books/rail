defmodule Rail.Tools.Actions.CreateSandboxHost do
  @moduledoc false

  alias Rail.Repo
  alias Rail.Tools.Schemas.SandboxHost

  @doc """
  Adds a host from what an admin typed, with a control token of its own. Returns `{:ok, %{host, token}}`: the token is
  in no other place, so it is shown once. `{:error, changeset}` when the attrs are invalid.
  """
  def create_sandbox_host(_scope, attrs) do
    token = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

    %SandboxHost{}
    |> SandboxHost.create_changeset(attrs)
    |> SandboxHost.token_changeset(token)
    |> Repo.insert()
    |> case do
      {:ok, host} ->
        Phoenix.PubSub.broadcast(Rail.PubSub, "sandbox_hosts", {:sandbox_host_changed, host.id})
        {:ok, %{host: host, token: token}}

      {:error, changeset} ->
        {:error, changeset}
    end
  end
end
