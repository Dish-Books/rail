defmodule Rail.Tools.Actions.GrantMac do
  @moduledoc false

  import Ecto.Query
  import Rail.Tools.Utils.SshCertificate

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.SandboxHost

  @config_dir "/tmp/rail-mac"
  @default_minutes 120

  @doc """
  Lends `os_process`'s task a Mac offering `:platform`, iOS or Android (`os_process`'s own by default), for
  `:minutes` (two hours by default): the task's own macOS user there, made the first time, and a fresh key with a certificate for it that is
  good until the grant expires. A task holding a grant already keeps its Mac and gets a fresh key for it. Returns
  `{:ok, grant, files}`, `files` being what the task's pod needs to reach it, `ssh -F #{@config_dir}/config mac`, or
  `ssh -F <dir>/config mac` with `:config_dir`, as
  `%{path: path, data: data, mode: mode}`; `{:error, :busy}` while every such Mac is lent to another task; or
  `{:error, reason}` said for a person.
  """
  def grant_mac(%OsProcess{} = os_process, opts) do
    case Keyword.get(opts, :platform, os_process.platform) do
      platform when platform in [:ios, :android] -> grant(os_process, platform, opts)
      _web -> {:error, "Only an iOS or Android check takes a Mac."}
    end
  end

  defp grant(%OsProcess{} = os_process, platform, opts) do
    %OsProcess{task: %Task{} = task} = os_process = Repo.preload(os_process, :task)
    now = DateTime.utc_now()
    expires_at = DateTime.shift(now, minute: Keyword.get(opts, :minutes, @default_minutes))
    release_expired(now)

    case held(task, os_process, platform, now) do
      {:ok, grant} ->
        lend(task, grant, opts)

      nil ->
        with {:ok, grant} <- take(task, os_process, platform, expires_at),
             {:error, _reason} = refused <- lend(task, grant, opts) do
          {:ok, _released} = grant |> Ecto.Changeset.change(released_at: DateTime.utc_now()) |> Repo.update()
          refused
        end
    end
  end

  defp lend(%Task{} = task, %MacGrant{} = grant, opts) do
    with %SandboxHost{} = host <- Repo.get(SandboxHost, grant.host_id) || {:error, :host_offline},
         {:ok, %{"user" => user}} <-
           HostSocket.call(host.id, "create", %{
             sandbox: task.id,
             path: task.checkout_path,
             scratch: task.scratch_path,
             project: task.project_id
           }),
         {:ok, grant} <- grant |> MacGrant.changeset(%{mac_user: user}) |> Repo.update(),
         {:ok, keys} <- ssh_certificate(user, grant.expires_at, grant.serial, grant.id) do
      {:ok, grant, files(host, user, keys, Keyword.get(opts, :config_dir, @config_dir))}
    else
      {:error, :host_offline} -> {:error, "The Mac went offline before it could make the task's user."}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp release_expired(now) do
    Repo.update_all(from(g in MacGrant, where: is_nil(g.released_at) and g.expires_at <= ^now), set: [released_at: now])
  end

  defp held(%Task{id: task_id}, %OsProcess{} = os_process, platform, now) do
    grants = Repo.all(from g in MacGrant, where: g.task_id == ^task_id and is_nil(g.released_at), preload: :host)

    case Enum.find(grants, &(MacGrant.live?(&1, now) and platform in &1.host.platforms)) do
      %MacGrant{} = grant ->
        {:ok, _moved} = grant |> Ecto.Changeset.change(os_process_id: os_process.id) |> Repo.update()
        {:ok, Repo.reload!(grant)}

      nil ->
        nil
    end
  end

  defp take(%Task{} = task, %OsProcess{} = os_process, platform, expires_at) do
    lent = Repo.all(from g in MacGrant, where: is_nil(g.released_at), select: g.host_id)

    candidates =
      from(h in SandboxHost, where: is_nil(h.removed_at) and h.id not in ^lent, order_by: [asc: h.name])
      |> Repo.all()
      |> Enum.filter(&(platform in &1.platforms and is_pid(HostSocket.whereis(&1.id))))

    Enum.reduce_while(candidates, {:error, :busy}, fn %SandboxHost{} = host, busy ->
      %MacGrant{task_id: task.id, os_process_id: os_process.id, host_id: host.id, sandbox_id: task.id}
      |> MacGrant.changeset(%{serial: System.unique_integer([:positive, :monotonic]), expires_at: expires_at})
      |> Repo.insert()
      |> case do
        {:ok, grant} -> {:halt, {:ok, grant}}
        # coveralls-ignore-next-line
        {:error, %Ecto.Changeset{}} -> {:cont, busy}
      end
    end)
  end

  defp files(%SandboxHost{} = host, user, %{private_key: key, certificate: certificate}, dir) do
    config = """
    Host mac
      HostName mac
      HostKeyAlias mac
      User #{user}
      IdentityFile #{dir}/key
      CertificateFile #{dir}/key-cert.pub
      IdentitiesOnly yes
      UserKnownHostsFile #{dir}/known_hosts
      StrictHostKeyChecking yes
      ProxyCommand rail-runner ssh-proxy
      ServerAliveInterval 20
    """

    [
      %{path: "#{dir}/key", data: key, mode: 0o600},
      %{path: "#{dir}/key-cert.pub", data: certificate, mode: 0o644},
      %{path: "#{dir}/known_hosts", data: "mac #{host.reported["ssh_host_key"]}\n", mode: 0o644},
      %{path: "#{dir}/config", data: config, mode: 0o644}
    ]
  end
end
