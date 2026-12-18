defmodule Rail.Tools.Schemas.Backend do
  @moduledoc """
  Schema for a CLI backend: where its executable lives, which models may be
  selected for it, and what the last usage probe found out about the account
  signed in to it.
  """
  use Rail.Schema

  alias Rail.Types.EncryptedBinary

  @names [:claude]
  @statuses [:not_configured, :signed_out, :unavailable, :ready]
  @session_labels ["Session", "5-Hour"]

  @primary_key {:id, UXID, autogenerate: true, prefix: "bkd"}
  schema "backends" do
    field :name, Ecto.Enum, values: @names
    field :label, :string
    field :executable_path, :string, default: ""

    embeds_many :models, Model, primary_key: false, on_replace: :delete do
      @derive Jason.Encoder
      field :id, :string
      field :display_name, :string
    end

    field :status, Ecto.Enum, values: @statuses, default: :not_configured
    field :account_label, :string
    field :account_detail, :string
    field :fetched_at, :utc_datetime_usec
    field :unavailable_reason, :string
    field :session_lost_at, :utc_datetime_usec
    field :credentials, EncryptedBinary, redact: true
    field :oauth_account, :map, redact: true

    embeds_many :usage, Usage, primary_key: false, on_replace: :delete do
      @derive Jason.Encoder
      field :name, :string
      field :count, :integer, default: 0
      field :details, :map, default: %{}
    end

    timestamps()
  end

  @config_fields [:name, :label, :executable_path]
  @required_config_fields [:name, :executable_path]
  @usage_fields [
    :name,
    :status,
    :account_label,
    :account_detail,
    :fetched_at,
    :unavailable_reason,
    :session_lost_at
  ]

  @doc "The CLI as a pod runs it: the copy the project's image carries, on its PATH. `executable_path` is Rail's own, for sign-in and usage."
  def command(%__MODULE__{name: name}), do: Atom.to_string(name)

  @doc "Returns the backends that can be configured."
  def names, do: @names

  @doc "Returns the statuses a usage probe can report."
  def statuses, do: @statuses

  @doc """
  Returns the environment variable a backend's CLI reads its config directory
  from.
  """
  def env_var(:claude), do: "CLAUDE_CONFIG_DIR"

  @doc """
  Returns the directory a backend's CLI runs in on Rail's side, one per backend: a cache of its login, which Rail
  writes from `credentials` before running the CLI and reads back after.
  """
  def config_dir(%__MODULE__{id: id}) when is_binary(id) do
    root = Application.get_env(:rail, :backends_root) || Path.join(System.user_home!(), ".rail/backends")
    Path.join(root, id)
  end

  @doc """
  Where Claude Code keeps its config in a task's pod: the task's own disk, so its conversations outlive the pod. It
  holds no login.
  """
  def sandbox_config_dir, do: "/tmp/rail-claude"

  @doc "What a CLI is called wherever Rail names it."
  def cli_name(:claude), do: "Claude Code"

  @doc """
  What an account is called wherever Rail names it: its CLI, then what the user
  called it or, failing that, who is signed in to it.
  """
  def display_name(%__MODULE__{name: name} = backend) do
    case short_name(backend) do
      account when is_binary(account) -> "#{cli_name(name)} · #{account}"
      nil -> cli_name(name)
    end
  end

  @doc "What tells an account apart from the others on its CLI, or nil when nothing does."
  def short_name(%__MODULE__{} = backend) do
    Enum.find([backend.label, backend.account_label], &(&1 not in [nil, ""]))
  end

  @doc "Why a run or a pass could not start: no signed-in account offers its role's model."
  def no_account_error(model, role_name) do
    "No signed-in account offers #{model}. Sign one in on Settings › Backends, or pick another model for #{role_name}."
  end

  @doc """
  How much room `backend` has for a new conversation on `model`, read from the
  usage its last probe stored.

  Each of the weekly and model's weekly windows is measured as its percent left
  over the square of the fraction of its length still to run. What a window has
  left is lost at its reset, so one about to reset stands well above one with
  more left that must last for days, and takes several turns at once before
  they spread. The 5-hour window the probe reads is left out, since not every
  account has one, and it counts only once a turn has hit it, as used up until
  it resets. The account stands at its
  tightest window, and at 0 while any window is used up. Returns its
  `standing`, its `tightest` window, the windows `used_up` and when the last of
  those `resets_at`. A window whose reset has passed counts as fresh.
  """
  def calculate_standing(%__MODULE__{usage: usage}, model, now \\ DateTime.utc_now()) do
    windows =
      for %{details: details} <- usage || [],
          window <- windows(details),
          counted?(window),
          measured = measure_window(window, model, now),
          is_map(measured),
          do: measured

    used_up = Enum.filter(windows, &(&1.remaining_percent <= 0))
    tightest = Enum.min_by(windows, & &1.measure, fn -> nil end)

    standing =
      cond do
        used_up != [] -> 0.0
        tightest -> tightest.measure
        true -> 100.0
      end

    resets_at =
      used_up |> Enum.map(& &1.resets_at) |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end)

    %{standing: standing, tightest: tightest, used_up: used_up, resets_at: resets_at}
  end

  @doc """
  Builds a changeset for the configuration the user owns: the label, the
  executable path and the models selectable on it.
  """
  def changeset(backend, attrs) do
    backend
    |> cast(attrs, @config_fields)
    |> update_change(:executable_path, &String.trim(&1 || ""))
    |> update_change(:label, &String.trim/1)
    |> validate_required(@required_config_fields)
    |> cast_embed(:models, with: &model_changeset/2)
  end

  @doc """
  Builds a changeset for what a usage probe reports. It never touches the
  executable path or the models, so a refresh cannot clobber the user's config.
  """
  def usage_changeset(backend, attrs) do
    backend
    |> cast(attrs, @usage_fields)
    |> validate_required([:name, :status])
    |> cast_embed(:usage, with: &usage_group_changeset/2)
  end

  @doc """
  Builds a changeset that marks the window a turn hit, `type` as the CLI names it, used up until `resets_at`, so no
  turn is placed on the account before then. The 5-hour window is the account's Session one, and any other its
  Weekly. The next usage probe replaces it with what the account reports.
  """
  def used_up_changeset(%__MODULE__{usage: usage} = backend, type, resets_at) do
    label = if type == "five_hour", do: "Session", else: "Weekly"

    window = %{
      "label" => label,
      "remaining_percent" => 0.0,
      "resets_at" => resets_at && DateTime.to_iso8601(resets_at),
      "hit" => true
    }

    groups = Enum.map(usage || [], &%{name: &1.name, count: &1.count, details: &1.details})

    groups =
      if Enum.any?(groups, &labeled?(&1, label)) do
        Enum.map(groups, &if(labeled?(&1, label), do: mark(&1, label, window), else: &1))
      else
        Enum.reverse([%{name: label, count: 1, details: %{"windows" => [window]}} | Enum.reverse(groups)])
      end

    usage_changeset(backend, %{name: backend.name, status: backend.status, usage: groups})
  end

  @doc "Builds a changeset for the account's login as the CLI last left it: its credentials and its account."
  def login_changeset(backend, attrs), do: cast(backend, attrs, [:credentials, :oauth_account])

  defp labeled?(%{details: details}, label), do: Enum.any?(windows(details), &(&1["label"] == label))

  defp mark(%{details: details} = group, label, window) do
    marked = Enum.map(windows(details), &if(&1["label"] == label, do: Map.merge(&1, window), else: &1))
    %{group | details: %{"windows" => marked}}
  end

  defp windows(%{"windows" => windows}) when is_list(windows), do: windows
  defp windows(%{"remaining_percent" => percent} = window) when is_number(percent), do: [window]
  defp windows(_unmeasured), do: []

  defp counted?(%{"label" => label} = window) when label in @session_labels, do: window["hit"] == true
  defp counted?(_window), do: true

  defp measure_window(%{"label" => label, "remaining_percent" => percent} = window, model, now)
       when is_binary(label) and is_number(percent) do
    with {kind, display, hours} <- window_kind(label, model) do
      resets_at = parse_reset(window["resets_at"])
      left = if resets_at, do: DateTime.diff(resets_at, now, :second) / 3600 / hours, else: 1.0

      if left <= 0 do
        %{kind: kind, label: display, remaining_percent: 100.0, resets_at: nil, measure: 100.0}
      else
        percent = percent |> max(0) |> min(100) |> Kernel./(1)
        left = min(left, 1.0)
        %{kind: kind, label: display, remaining_percent: percent, resets_at: resets_at, measure: percent / (left * left)}
      end
    end
  end

  defp measure_window(_window, _model, _now), do: nil

  defp window_kind(label, _model) when label in @session_labels, do: {:five_hour, "5-hour", 5}
  defp window_kind("Weekly", _model), do: {:weekly, "Weekly", 168}

  defp window_kind("Weekly · " <> model_name = label, model) when is_binary(model) do
    slug = model_name |> String.downcase() |> String.replace([" ", "."], "-")
    if String.contains?(String.downcase(model), slug), do: {:model_weekly, label, 168}
  end

  defp window_kind(_label, _model), do: nil

  defp parse_reset(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      {:error, _reason} -> nil
    end
  end

  defp parse_reset(at) when is_integer(at) do
    unit = if at > 10_000_000_000, do: :millisecond, else: :second
    DateTime.from_unix!(at, unit)
  end

  defp parse_reset(_unknown), do: nil

  defp model_changeset(model, attrs) do
    model
    |> cast(attrs, [:id, :display_name])
    |> update_change(:id, &String.trim/1)
    |> update_change(:display_name, &String.trim/1)
    |> validate_required([:id])
    |> default_display_name()
  end

  defp default_display_name(changeset) do
    case get_field(changeset, :display_name) do
      name when is_binary(name) and name != "" -> changeset
      _blank -> put_change(changeset, :display_name, get_field(changeset, :id))
    end
  end

  defp usage_group_changeset(usage, attrs) do
    usage
    |> cast(attrs, [:name, :count, :details])
    |> validate_required([:name])
    |> validate_number(:count, greater_than_or_equal_to: 0)
  end
end
