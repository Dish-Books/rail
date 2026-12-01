defmodule Rail.Tools.Schemas.SshAuthority do
  @moduledoc """
  The SSH certificate authority every Mac trusts for the users it lends to tasks: Rail signs each grant's key with it,
  and rail-host fetches its public key (docs/sandbox-hosts.md). There is one, made the first time a grant needs it.
  """
  use Rail.Schema

  @primary_key {:id, UXID, autogenerate: true, prefix: "sca"}
  schema "ssh_authorities" do
    # The OpenSSH private key, encrypted at rest.
    field :private_key, Rail.Types.EncryptedBinary, redact: true
    field :public_key, :string

    timestamps()
  end

  def changeset(authority, attrs) do
    authority
    |> cast(attrs, [:private_key, :public_key])
    |> validate_required([:private_key, :public_key])
  end
end
