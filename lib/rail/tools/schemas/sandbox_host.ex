defmodule Rail.Tools.Schemas.SandboxHost do
  @moduledoc """
  A Mac that lends its iOS Simulator and Android emulator to tasks whose pods need them, over SSH that Rail tunnels to
  it through its control socket, and how it reaches Rail. docs/sandbox-hosts.md.
  """
  use Rail.Schema

  @platforms [:ios, :android]
  @connections [:access, :private]

  @primary_key {:id, UXID, autogenerate: true, prefix: "hst"}
  schema "sandbox_hosts" do
    field :name, :string
    field :platforms, {:array, Ecto.Enum}, values: @platforms, default: []
    field :connection, Ecto.Enum, values: @connections, default: :access
    # SHA-256 of the token its control socket opens with; the token itself is shown once and never kept.
    field :token_hash, :binary, redact: true
    # The Access service token's client ID it must come with, so one host's token cannot speak for another.
    field :access_client_id, :string
    # What it last said it has: `slots`, its `ssh_host_key`, and its `version`, `os` and `arch`.
    field :reported, :map, default: %{}
    field :connected_at, :utc_datetime_usec
    field :seen_at, :utc_datetime_usec
    field :address, :string
    field :removed_at, :utc_datetime_usec

    timestamps()
  end

  @doc "What an admin sets on a new host."
  def create_changeset(host, attrs), do: changeset(host, attrs)

  @doc "What an admin may change on a host."
  def changeset(host, attrs) do
    host
    |> cast(scrub_platforms(attrs), [:name, :platforms, :connection, :access_client_id])
    |> update_change(:name, &trim/1)
    |> update_change(:access_client_id, &trim/1)
    |> validate_required([:name, :connection])
    |> validate_length(:name, max: 80)
    |> then(&if(get_field(&1, :platforms) == [], do: add_error(&1, :platforms, "pick at least one"), else: &1))
    |> unique_constraint(:name, name: :sandbox_hosts_live_name_index)
  end

  @doc "Sets the hash of a new control token."
  def token_changeset(host, token) when is_binary(token), do: change(host, token_hash: hash_token(token))

  @doc "Records what Rail learned of the host as it connected, reported or dropped."
  def connection_changeset(host, attrs) do
    cast(host, attrs, [:reported, :connected_at, :seen_at, :address])
  end

  @doc "Takes the host off the list; its row stays for the sandboxes that name it, and its token stops working."
  def remove_changeset(host), do: change(host, removed_at: DateTime.utc_now(), token_hash: nil)

  def hash_token(token) when is_binary(token), do: :crypto.hash(:sha256, token)

  def platforms, do: @platforms
  def connections, do: @connections

  # A form sends a blank beside its boxes, so that ticking none still says so.
  defp scrub_platforms(%{"platforms" => platforms} = attrs) when is_list(platforms),
    do: %{attrs | "platforms" => Enum.reject(platforms, &(&1 == ""))}

  defp scrub_platforms(attrs), do: attrs

  defp trim(text) when is_binary(text), do: String.trim(text)
  defp trim(nil), do: nil
end
