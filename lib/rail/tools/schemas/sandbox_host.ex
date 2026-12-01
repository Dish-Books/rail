defmodule Rail.Tools.Schemas.SandboxHost do
  @moduledoc """
  A machine other than Rail's own that sandboxes run on, and how it reaches Rail. Rail's own host is Docker, read from
  config, and has no row. docs/sandbox-hosts.md.
  """
  use Rail.Schema

  alias Rail.Tools.Schemas.SandboxHostK8s

  @engines [:mac, :k8s]
  @platforms [:web, :ios, :android]
  @connections [:access, :private]

  @primary_key {:id, UXID, autogenerate: true, prefix: "hst"}
  schema "sandbox_hosts" do
    field :name, :string
    field :engine, Ecto.Enum, values: @engines
    field :platforms, {:array, Ecto.Enum}, values: @platforms, default: []
    field :connection, Ecto.Enum, values: @connections, default: :access
    # SHA-256 of the token its control socket opens with; the token itself is shown once and never kept.
    field :token_hash, :binary, redact: true
    # The Access service token's client ID it must come with, so one host's token cannot speak for another.
    field :access_client_id, :string
    # What it last said it has: `cpus`, `memory_gb` and `slots` for sandboxes, and its `version`, `os` and `arch`.
    field :reported, :map, default: %{}
    field :connected_at, :utc_datetime_usec
    field :seen_at, :utc_datetime_usec
    field :address, :string
    field :removed_at, :utc_datetime_usec
    # A k8s host's namespace, node pool and images; nil on a Mac.
    embeds_one :k8s, SandboxHostK8s, on_replace: :update

    timestamps()
  end

  @doc "What an admin sets on a new host: its engine as well, which stays as it is after."
  def create_changeset(host, attrs) do
    host
    |> cast(attrs, [:engine])
    |> validate_required([:engine])
    |> changeset(attrs)
  end

  @doc """
  Whether the host is driven through its own control socket, as a Mac's rail-host is: a k8s host is driven through its
  cluster's API and has no control token.
  """
  def control_socket?(%__MODULE__{engine: engine}), do: engine != :k8s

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
    |> k8s()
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

  def engines, do: @engines
  def platforms, do: @platforms
  def connections, do: @connections

  @doc "Whether placement may put a sandbox here at all: only engines Rail can drive."
  def placeable?(%__MODULE__{engine: engine, removed_at: nil}) when engine in @engines, do: true
  def placeable?(%__MODULE__{}), do: false

  # A cluster's pods dial Rail's private address, with no rail-host to relay them through Access, and are Linux: they
  # run web's sandboxes only.
  defp k8s(changeset) do
    if get_field(changeset, :engine) == :k8s do
      changeset
      |> cast_embed(:k8s, required: true)
      |> then(fn changeset ->
        if get_field(changeset, :connection) == :private,
          do: changeset,
          else: add_error(changeset, :connection, "is private for a k8s host: its pods dial Rail directly")
      end)
      |> validate_subset(:platforms, [:web], message: "is web only on a k8s host: its pods run Linux")
    else
      changeset
    end
  end

  # A form sends a blank beside its boxes, so that ticking none still says so.
  defp scrub_platforms(%{"platforms" => platforms} = attrs) when is_list(platforms),
    do: %{attrs | "platforms" => Enum.reject(platforms, &(&1 == ""))}

  defp scrub_platforms(attrs), do: attrs

  defp trim(text) when is_binary(text), do: String.trim(text)
  defp trim(nil), do: nil
end
