defmodule Rail.Tools.Actions.CreateSandboxHost do
  @moduledoc false

  alias Rail.Repo
  alias Rail.Tools.Schemas.SandboxHost

  @doc """
  Adds a host from what an admin typed, with a control token of its own. Returns `{:ok, %{host, token}}`: the token is
  in no other place, so it is shown once. A k8s host has no control socket, so no token: its `token` is nil.
  `{:error, changeset}` when the attrs are invalid.
  """
  def create_sandbox_host(_scope, attrs) do
    changeset = SandboxHost.create_changeset(%SandboxHost{}, attrs)

    token =
      if SandboxHost.control_socket?(Ecto.Changeset.apply_changes(changeset)),
        do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

    changeset
    |> then(&if(token, do: SandboxHost.token_changeset(&1, token), else: &1))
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
