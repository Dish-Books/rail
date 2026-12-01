defmodule Rail.Tools.Actions.SshAuthorityPublicKeyTest do
  use Rail.DataCase, async: true

  alias Rail.Tools
  alias Rail.Tools.Schemas.SshAuthority

  test "is the public key of Rail's one certificate authority, made the first time it is asked for" do
    assert "ssh-ed25519 " <> _rest = key = Tools.ssh_authority_public_key()
    assert String.ends_with?(key, " rail-mac-ca")
    assert Tools.ssh_authority_public_key() == key

    assert [%SshAuthority{public_key: ^key, private_key: "-----BEGIN OPENSSH PRIVATE KEY-----" <> _key}] =
             Repo.all(SshAuthority)
  end

  test "an authority ssh-keygen could not make is not made" do
    stub(Tools, :run, fn "ssh-keygen", _args, [stderr_to_stdout: true] -> {"ssh-keygen: out of entropy\n", 1} end)
    assert_raise MatchError, fn -> Tools.ssh_authority_public_key() end
    assert Repo.all(SshAuthority) == []
  end
end
