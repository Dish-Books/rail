defmodule Rail.Tools.Utils.SshCertificate do
  @moduledoc false

  import Rail.Tools.Utils.EnsureSshAuthority

  alias Rail.Tools

  @doc """
  Makes a fresh ed25519 key and signs it with Rail's SSH certificate authority for `principal` alone, valid from a
  minute ago until `until`, with `serial` and `key_id`, made the first time it is needed. Returns
  `{:ok, %{private_key: key, certificate: cert}}`, both OpenSSH text, or `{:error, output}`. Only `ssh-keygen` touches
  the keys, in a folder of its own that is gone when it returns.
  """
  def ssh_certificate(principal, %DateTime{} = until, serial, key_id) do
    authority = ensure_ssh_authority()
    dir = Path.join(System.tmp_dir!(), "rail-ssh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)

    try do
      ca = Path.join(dir, "ca")
      key = Path.join(dir, "key")
      File.write!(ca, authority.private_key)
      File.chmod!(ca, 0o600)
      validity = "-1m:" <> Calendar.strftime(DateTime.shift_zone!(until, "Etc/UTC"), "%Y%m%d%H%M%SZ")

      with {:ok, _made} <- keygen(["-q", "-t", "ed25519", "-N", "", "-C", key_id, "-f", key]),
           {:ok, _signed} <-
             keygen([
               "-q",
               "-s",
               ca,
               "-I",
               key_id,
               "-n",
               principal,
               "-V",
               validity,
               "-z",
               to_string(serial),
               key <> ".pub"
             ]) do
        {:ok, %{private_key: File.read!(key), certificate: File.read!(key <> "-cert.pub")}}
      end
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
