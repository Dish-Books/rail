defmodule Rail.Projects.Schemas.Project do
  @moduledoc false
  use Rail.Schema

  alias Rail.Issues.Schemas.Issue
  alias Rail.Projects.Schemas.PlatformPath
  alias Rail.Projects.Schemas.PlatformSettings
  alias Rail.Projects.Schemas.SlackChannel
  alias Rail.Projects.Schemas.SlackWorkspace
  alias Rail.Types.EncryptedBinary
  alias Rail.Users.Schemas.User

  @primary_key {:id, UXID, autogenerate: true, prefix: "prj"}
  schema "projects" do
    field :name, :string
    field :github_repo, :string
    field :github_installation_id, :integer
    field :key, :string
    field :default_branch, :string
    field :env_file, EncryptedBinary, redact: true
    field :active, :boolean, default: true
    field :setup_script, :string
    field :sandbox_image, :string
    field :ci_command, :string
    field :ci_timeout_minutes, :integer, default: 30
    field :ci_reserved_cpus, :integer, default: 1
    field :ci_reserved_memory_gb, :integer
    field :account_seed_command, :string

    field :qa_skip_paths, {:array, :string},
      default: [
        "**/*_test.exs",
        "**/test/**",
        "**/*.test.{ts,tsx,js}",
        "**/*Tests.swift",
        "**/src/androidTest/**",
        "**/*.md"
      ]

    embeds_many :platform_paths, PlatformPath, on_replace: :delete
    embeds_many :platform_settings, PlatformSettings, on_replace: :delete

    belongs_to :triage_user, User
    belongs_to :learnings_slack_workspace, SlackWorkspace
    field :learnings_channel_external_id, :string

    has_many :slack_channels, SlackChannel, on_replace: :delete

    timestamps()
  end

  @fields [
    :name,
    :github_repo,
    :github_installation_id,
    :key,
    :default_branch,
    :active,
    :setup_script,
    :sandbox_image,
    :ci_command,
    :ci_timeout_minutes,
    :ci_reserved_cpus,
    :ci_reserved_memory_gb,
    :account_seed_command,
    :qa_skip_paths,
    :triage_user_id,
    :learnings_slack_workspace_id,
    :learnings_channel_external_id
  ]

  @required_fields [
    :name,
    :github_repo,
    :github_installation_id,
    :key,
    :default_branch,
    :ci_reserved_cpus
  ]

  def changeset(project, attrs) do
    project
    |> cast(lines(attrs), @fields)
    |> validate_required(@required_fields)
    |> validate_format(:key, ~r/^[a-z0-9][a-z0-9_-]*$/i, message: "use letters, digits, - and _")
    |> validate_length(:key, max: 20)
    |> unique_constraint(:key)
    |> lock_key_once_issues_exist()
    |> validate_change(:setup_script, &validate_setup_script/2)
    |> validate_format(:sandbox_image, ~r/\A[a-z0-9][a-z0-9._\/:@-]*\z/, message: "must be an image reference")
    |> validate_number(:ci_timeout_minutes, greater_than: 0, message: "must be at least a minute")
    |> validate_number(:ci_reserved_cpus, greater_than: 0, message: "must be at least 1 CPU")
    |> validate_number(:ci_reserved_memory_gb, greater_than: 0, message: "must be at least 1 GB")
    |> foreign_key_constraint(:triage_user_id)
    |> validate_learnings_channel()
    |> foreign_key_constraint(:learnings_slack_workspace_id)
    |> unique_constraint(:github_repo)
    |> cast_assoc(:slack_channels)
    |> cast_embed(:platform_paths)
    |> cast_embed(:platform_settings)
    |> validate_change(:platform_settings, fn :platform_settings, settings ->
      platforms = for %{action: action} = setting <- settings, action != :replace, do: get_field(setting, :platform)
      if platforms == Enum.uniq(platforms), do: [], else: [platform_settings: "has a platform twice"]
    end)
  end

  @doc "Sets `project`'s `.env`, the text Rail writes into each of its task checkouts."
  def env_file_changeset(%__MODULE__{} = project, text) when is_binary(text), do: change(project, env_file: text)

  @doc "Where Rail keeps `project`'s clone, a cache it clones again from GitHub whenever it is missing."
  def clone_path(%__MODULE__{id: id}) when is_binary(id), do: Path.join(Rail.projects_root(), id)

  @doc """
  What `platform` runs with on `project`: its setup script, toolchain command, CI command and timeout, the CPUs and
  memory its commands reserve, and the env its sandbox adds. Web's are the project's own fields; a mobile platform
  with no settings has none of them, and a mobile platform's commands reserve nothing of their own, since the Mac
  they run on is lent to the task whole.
  """
  def platform_settings(%__MODULE__{} = project, :web) do
    %{
      platform: :web,
      setup_script: project.setup_script,
      toolchain_command: nil,
      ci_command: project.ci_command,
      ci_timeout_minutes: project.ci_timeout_minutes,
      reserved_cpus: project.ci_reserved_cpus,
      reserved_memory_gb: project.ci_reserved_memory_gb,
      env: %{}
    }
  end

  def platform_settings(%__MODULE__{platform_settings: settings}, platform) when platform in [:ios, :android] do
    case Enum.find(settings, &(&1.platform == platform)) do
      %PlatformSettings{} = found ->
        found |> Map.from_struct() |> Map.delete(:id) |> Map.merge(%{reserved_cpus: nil, reserved_memory_gb: nil})

      nil ->
        %{
          platform: platform,
          setup_script: nil,
          toolchain_command: nil,
          ci_command: nil,
          ci_timeout_minutes: 30,
          reserved_cpus: nil,
          reserved_memory_gb: nil,
          env: %{}
        }
    end
  end

  @doc "What a Mac host runs on the default branch to build the project's cache: iOS's toolchain, then Android's."
  def mac_cache_command(%__MODULE__{} = project) do
    commands = for platform <- [:ios, :android], do: platform_settings(project, platform).toolchain_command

    case Enum.reject(commands, &(&1 in [nil, ""])) do
      [] -> nil
      commands -> commands |> Enum.uniq() |> Enum.join(" && ")
    end
  end

  defp lines(attrs) do
    attrs
    |> Map.update("qa_skip_paths", nil, &if(is_binary(&1), do: split_lines(&1), else: &1))
    |> Map.update("platform_paths", nil, &if(is_binary(&1), do: rules(&1), else: &1))
    |> Map.reject(fn {key, value} -> key in ["qa_skip_paths", "platform_paths"] and is_nil(value) end)
  end

  defp split_lines(text), do: text |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp rules(text) do
    for {line, index} <- Enum.with_index(split_lines(text)), into: %{} do
      case String.split(line, ~r/\s*(?:->|→|\s)\s*/u, trim: true) do
        [glob, platform] -> {to_string(index), %{"glob" => glob, "platform" => platform}}
        _other -> {to_string(index), %{"glob" => line, "platform" => nil}}
      end
    end
  end

  defp lock_key_once_issues_exist(%Ecto.Changeset{data: %{id: id}} = changeset) when is_binary(id) do
    if changed?(changeset, :key) do
      prepare_changes(changeset, fn prepared ->
        if prepared.repo.exists?(from i in Issue, where: i.project_id == ^id) do
          prepared
          |> add_error(:key, "cannot change once the project has issues")
          |> prepared.repo.rollback()
        else
          prepared
        end
      end)
    else
      changeset
    end
  end

  defp lock_key_once_issues_exist(changeset), do: changeset

  defp validate_learnings_channel(changeset) do
    if get_field(changeset, :learnings_channel_external_id),
      do: validate_required(changeset, [:learnings_slack_workspace_id]),
      else: changeset
  end

  defp validate_setup_script(:setup_script, path) do
    if Path.type(path) == :relative and ".." not in Path.split(path),
      do: [],
      else: [setup_script: "must be a path inside the repository"]
  end
end
