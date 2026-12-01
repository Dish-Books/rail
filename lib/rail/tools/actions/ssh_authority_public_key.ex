defmodule Rail.Tools.Actions.SshAuthorityPublicKey do
  @moduledoc false

  import Rail.Tools.Utils.EnsureSshAuthority

  @doc "The public key of Rail's SSH certificate authority, which every Mac's sshd trusts for its tasks' users."
  def ssh_authority_public_key, do: ensure_ssh_authority().public_key
end
