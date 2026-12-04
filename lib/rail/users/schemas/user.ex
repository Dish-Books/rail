defmodule Rail.Users.Schemas.User do
  @moduledoc false
  use Rail.Schema

  alias Rail.Types.EncryptedBinary

  @roles [:support, :tester, :dev]

  @primary_key {:id, UXID, autogenerate: true, prefix: "usr"}
  schema "users" do
    field :github_id, :string
    field :login, :string
    field :name, :string
    field :email, :string
    field :avatar_url, :string
    field :admin, :boolean, default: false
    field :roles, {:array, Ecto.Enum}, values: @roles, default: [:dev]
    field :tech_lead, :boolean, default: false
    field :project_ids, {:array, :string}, default: []
    field :github_token, EncryptedBinary, redact: true
    field :github_refresh_token, EncryptedBinary, redact: true
    field :github_token_expires_at, :utc_datetime_usec
    field :slack_user_id, :string
    field :slack_team_id, :string
    field :slack_name, :string
    field :slack_access_token, EncryptedBinary, redact: true
    field :slack_notifications, :boolean, default: false
    field :slack_support_notifications, :boolean, default: false
    field :intercom_admin_id, :string
    field :intercom_app_id, :string
    field :intercom_name, :string
    field :intercom_access_token, EncryptedBinary, redact: true
    field :issues_filters, :map, default: %{}
    field :signing_key, EncryptedBinary, redact: true
    field :signing_public_key, :string
    field :signing_key_github_id, :integer
    field :removed_at, :utc_datetime_usec

    has_many :tokens, Rail.Users.Schemas.UserToken, on_delete: :delete_all

    timestamps()
  end

  @slack_notification_fields [:slack_notifications, :slack_support_notifications]

  @issues_filter_keys ["priority", "mine", "finished", "cycle", "owner"]

  @updatable_fields [
    :github_id,
    :login,
    :name,
    :email,
    :avatar_url,
    :admin,
    :roles,
    :tech_lead,
    :project_ids,
    :github_token,
    :github_refresh_token,
    :github_token_expires_at,
    :slack_user_id,
    :slack_team_id,
    :slack_name,
    :slack_access_token,
    :intercom_admin_id,
    :intercom_app_id,
    :intercom_name,
    :intercom_access_token,
    :signing_key,
    :signing_public_key,
    :signing_key_github_id
  ]

  def changeset(user, attrs) do
    user
    |> cast(attrs, @updatable_fields)
    |> update_change(:project_ids, &(&1 |> Enum.reject(fn id -> id == "" end) |> Enum.uniq()))
    |> validate_required([:email])
    |> validate_roles()
    |> unique_constraint(:github_id)
    |> unique_constraint(:login)
    |> unique_constraint(:email)
    |> then(fn changeset ->
      if fetch_change(changeset, :slack_user_id) == {:ok, nil},
        do: changeset |> force_change(:slack_notifications, false) |> force_change(:slack_support_notifications, false),
        else: changeset
    end)
  end

  @doc "The roles, in the order the Users screen lists them."
  def roles, do: @roles

  @doc "Keeps a changeset's roles in the order `roles/0` lists them, requiring at least one."
  def validate_roles(changeset) do
    changeset
    |> update_change(:roles, fn roles -> Enum.filter(@roles, &(&1 in List.wrap(roles))) end)
    |> validate_length(:roles, min: 1, message: "pick at least one role")
  end

  @doc """
  Writes a GitHub profile onto the user, who then must have both its id and login.
  """
  def github_changeset(user, attrs) do
    user
    |> changeset(attrs)
    |> validate_required([:github_id, :login])
  end

  @doc """
  Turns the user's Slack notifications on or off, refusing on for someone with no Slack account to message.
  """
  def slack_notifications_changeset(user, attrs) do
    changeset =
      user
      |> cast(attrs, @slack_notification_fields)
      |> validate_required(@slack_notification_fields)

    Enum.reduce(@slack_notification_fields, changeset, fn field, acc ->
      if get_change(acc, field) == true and is_nil(get_field(acc, :slack_user_id)),
        do: add_error(acc, field, "connect Slack first"),
        else: acc
    end)
  end

  @doc """
  Replaces the Issues filters the user last set, keeping only the remembered keys with string values.
  """
  def issues_filters_changeset(user, attrs) do
    user
    |> cast(attrs, [:issues_filters])
    |> validate_required([:issues_filters])
    |> update_change(
      :issues_filters,
      &Map.filter(Map.take(&1, @issues_filter_keys), fn {_key, value} -> is_binary(value) end)
    )
  end

  @doc """
  True when this user has a signing key Rail can commit with.
  """
  def signing?(%__MODULE__{signing_key: key}) when is_binary(key), do: true
  def signing?(%__MODULE__{}), do: false

  @doc """
  The signing key's fingerprint, as GitHub shows it, or nil when there is none.

  The public key is stored as an OpenSSH `ssh-ed25519 <base64> <comment>`
  line, so the fingerprint is the sha256 of the decoded blob.
  """
  def signing_fingerprint(%__MODULE__{signing_public_key: line}) when is_binary(line) do
    case String.split(line, " ") do
      [_type, blob | _comment] ->
        digest = :sha256 |> :crypto.hash(Base.decode64!(blob)) |> Base.encode64(padding: false)
        "SHA256:" <> digest

      _malformed ->
        nil
    end
  end

  def signing_fingerprint(%__MODULE__{}), do: nil
end
