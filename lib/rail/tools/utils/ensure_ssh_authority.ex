defmodule Rail.Tools.Utils.EnsureSshAuthority do
  @moduledoc false

  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.SshAuthority

  # One authority, ever: two first grants at once make it once between them.
  @authority_id "sca_rail"

  @doc "Rail's certificate authority, made the first time it is asked for."
  def ensure_ssh_authority do
    case Repo.get(SshAuthority, @authority_id) do
      %SshAuthority{} = authority -> authority
      nil -> make_authority()
    end
  end

  defp make_authority do
    dir = Path.join(System.tmp_dir!(), "rail-ssh-ca-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      key = Path.join(dir, "ca")
      {:ok, _made} = keygen(["-q", "-t", "ed25519", "-N", "", "-C", "rail-mac-ca", "-f", key])

      %SshAuthority{id: @authority_id}
      |> SshAuthority.changeset(%{private_key: File.read!(key), public_key: String.trim(File.read!(key <> ".pub"))})
      |> Repo.insert!(on_conflict: :nothing, conflict_target: :id)

      Repo.get!(SshAuthority, @authority_id)
    after
      File.rm_rf!(dir)
    end
  end

  defp keygen(args) do
    case Tools.run("ssh-keygen", args, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, _code} -> {:error, String.trim(output)}
    end
  end
end
