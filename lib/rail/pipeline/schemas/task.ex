defmodule Rail.Pipeline.Schemas.Task do
  @moduledoc """
  Schema for a task moving through the development pipeline.

  The stage enum spans the whole pipeline, including the stages nothing drives
  yet: a task can be parked at one of those, it just has no run to show for it.
  """
  use Rail.Schema

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.CoderabbitReview
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles.Schemas.Role
  alias Rail.Scope
  alias Rail.Users.Schemas.User

  # The linear pipeline, then stages a task can be parked in off that path.
  # `:split` is a parent whose children carry the work, and it waits there until they merge.
  # `:finalize` has no run of its own: the Review lead's run stays the task's while a person merges it.
  # `:custom` is one of the custom stages its issue's workflow named, which `custom_stage` says.
  @stages [
    :plan,
    :custom,
    :engineer,
    :review,
    :finalize,
    :merged,
    :split
  ]

  @platforms [:web, :ios, :android]

  @primary_key {:id, UXID, autogenerate: true, prefix: "tsk"}
  schema "tasks" do
    field :stage, Ecto.Enum, values: @stages, default: :plan
    field :custom_stage, :string
    field :worktree_name, :string
    field :worktree_path, :string
    field :scratch_path, :string
    field :merged_at, :utc_datetime_usec
    field :cleaned_up_at, :utc_datetime_usec
    # A block of ports on this machine, unique across every project's tasks.
    field :worktree_slot, :integer
    field :worktree_setup_at, :utc_datetime_usec
    # What its plan expects to touch, what a person added, and those with what its diff touches.
    field :planned_platforms, {:array, Ecto.Enum}, values: @platforms, default: []
    field :added_platforms, {:array, Ecto.Enum}, values: @platforms, default: []
    field :platforms, {:array, Ecto.Enum}, values: @platforms, default: [:web]
    # The platform the engineer's sandbox was placed for, its hardest at its first turn, kept for the task's life.
    field :sandbox_platform, Ecto.Enum, values: @platforms
    # The pull request Rail opened, as a draft, the first time the branch was pushed.
    field :pr_number, :integer
    field :pr_url, :string
    field :pr_is_draft, :boolean
    # Set once the curator has distilled the finished task, so it is never read twice.
    field :learnings_extracted_at, :utc_datetime_usec
    # A child of a split: its place in it, from 1, and the earlier places it waits on to merge.
    field :split_position, :integer
    field :builds_on, {:array, :integer}, default: []
    # Finalize: who marked it ready, a merge started and not yet answered, GitHub's refusal and the squash commit.
    field :marked_ready_at, :utc_datetime_usec
    # How the branch stood against the default branch when Rail last looked, for the Update the page offers.
    field :base_behind, :boolean, default: false
    field :base_conflicts, {:array, :string}, default: []
    field :base_checked_at, :utc_datetime_usec
    field :merge_started_at, :utc_datetime_usec
    field :merge_error, :string
    field :merge_error_at, :utc_datetime_usec
    field :merge_sha, :string

    belongs_to :project, Project
    belongs_to :marked_ready_by, User
    belongs_to :merged_by, User
    belongs_to :issue, Issue
    belongs_to :parent_task, __MODULE__

    has_many :children, __MODULE__, foreign_key: :parent_task_id, preload_order: [asc: :split_position]

    has_many :coderabbit_reviews, CoderabbitReview
    has_many :questions, Question
    has_many :rounds, Round, preload_order: [asc: :number]
    has_many :runs, Run

    timestamps()
  end

  @cast_fields [
    :issue_id,
    :stage,
    :custom_stage,
    :worktree_name,
    :worktree_path,
    :scratch_path,
    :merged_at,
    :cleaned_up_at,
    :worktree_slot,
    :worktree_setup_at,
    :planned_platforms,
    :added_platforms,
    :platforms,
    :sandbox_platform,
    :pr_number,
    :pr_url,
    :pr_is_draft,
    :learnings_extracted_at,
    :split_position,
    :builds_on,
    :marked_ready_by_id,
    :marked_ready_at,
    :merge_started_at,
    :merge_error,
    :merge_error_at,
    :merged_by_id,
    :merge_sha,
    :base_behind,
    :base_conflicts,
    :base_checked_at
  ]

  @required_fields [
    :project_id,
    :issue_id,
    :stage,
    :worktree_name,
    :worktree_path,
    :scratch_path
  ]

  @doc """
  Builds a changeset for a task.
  The project_id cannot be set from attrs and must be supplied directly.
  """
  def changeset(task, attrs, project_id \\ nil) do
    task
    |> cast(attrs, @cast_fields)
    |> maybe_put_project_id(project_id)
    |> validate_required(@required_fields)
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:issue_id)
    |> unique_constraint(:issue_id)
    |> unique_constraint(:worktree_slot, name: :tasks_worktree_slot_index)
    |> unique_constraint(:split_position, name: :tasks_parent_task_id_split_position_index)
    |> validate_number(:split_position, greater_than: 0)
    |> validate_builds_on()
    |> validate_custom_stage()
  end

  @doc """
  A changeset putting the task back at Plan for Back to Plan: its pull request, worktree slot and setup, Finalize
  and merge fields and base check are cleared, since all of them belong to the work it erases.
  """
  def return_to_plan_changeset(%__MODULE__{} = task) do
    change(task,
      stage: :plan,
      pr_number: nil,
      pr_url: nil,
      pr_is_draft: nil,
      worktree_slot: nil,
      worktree_setup_at: nil,
      marked_ready_at: nil,
      marked_ready_by_id: nil,
      base_behind: false,
      base_conflicts: [],
      base_checked_at: nil,
      merge_started_at: nil,
      merge_error: nil,
      merge_error_at: nil,
      merge_sha: nil
    )
  end

  @doc """
  True when the scope's user owns the task's issue. Requires `issue` to be preloaded.
  """
  def owned_by?(%__MODULE__{issue: %Issue{owner_user_id: owner_id}}, %Scope{user: user}),
    do: is_binary(owner_id) and is_map(user) and owner_id == user.id

  @doc """
  The first of the hundred ports the worktree of a task holding a slot owns.

  Starts well above the 4000s, where checkouts set up by hand pick their own.
  """
  def port_base(%__MODULE__{worktree_slot: slot}) when is_integer(slot), do: 20_000 + slot * 100

  @doc """
  The bare repository Rail keeps for the task beside its checkout, which no sandbox can write: every git read about
  the task runs there.
  """
  def repo_path(%__MODULE__{worktree_path: path}) when is_binary(path), do: path <> ".git"

  @doc """
  True when the task's repository is on disk. `worktree_path` is always set, so it says where the work belongs, not
  whether it is still there: cleanup removes the repository and leaves the path alone.
  """
  def worktree_present?(%__MODULE__{worktree_path: path} = task) when is_binary(path), do: File.dir?(repo_path(task))
  def worktree_present?(%__MODULE__{worktree_path: nil}), do: false

  @doc """
  True when any run on this task is executing, the curator's aside when roles are loaded: it changes nothing, so it
  holds nothing back. Requires `runs` preloaded; without their `role` the curator's counts too.
  """
  def running?(%__MODULE__{runs: runs}) when is_list(runs),
    do: Enum.any?(runs, &(Run.running?(&1) and not match?(%Run{role: %Role{stage: :curator}}, &1)))

  def running?(%__MODULE__{}), do: false

  @doc """
  True when `task` is at Plan with its first round sent to the tech leads and not approved, so the plan waits on
  them. Requires `rounds` to be preloaded, and reads a task without them as not sent.
  """
  def plan_sent?(%__MODULE__{stage: :plan, rounds: [%Round{ready_at: %DateTime{}, approved_at: nil} | _later]}), do: true

  def plan_sent?(%__MODULE__{}), do: false

  def stages, do: @stages

  @doc """
  The stage of the role a person talks to about a task at `stage`: at Review and Finalize that is the review
  agent, beside the runs that check each round. No role's stage is `:custom`; `works_stage?/2` finds that one.
  """
  def role_stage(:review), do: :review_lead
  def role_stage(:finalize), do: :review_lead
  def role_stage(stage) when is_atom(stage), do: stage

  @doc """
  True when `role` works the stage `task` is at: at a custom stage the role of that stage's name, and otherwise the
  one `role_stage/1` names.
  """
  def works_stage?(%__MODULE__{stage: :custom, custom_stage: name}, %Role{custom_stage: role_name}),
    do: is_binary(name) and name == role_name

  def works_stage?(%__MODULE__{stage: stage}, %Role{stage: role_stage}),
    do: is_atom(role_stage) and role_stage != nil and role_stage == role_stage(stage)

  @doc "The stage `task` is at as its issue's sequence names it, a custom one as `{:custom, name}`."
  def current_stage(%__MODULE__{stage: :custom, custom_stage: name}), do: {:custom, name}
  def current_stage(%__MODULE__{stage: stage}), do: stage

  @doc "The issue's entry, with its prompt, for the custom stage `task` is at, or nil. Requires `issue`."
  def custom_stage(%__MODULE__{stage: :custom, custom_stage: name, issue: %Issue{} = issue}),
    do: Issue.custom_stage(issue, name)

  def custom_stage(%__MODULE__{}), do: nil

  @checks [:qa, :review]

  @doc "The stages of the runs that check a Review round and hold back the review agent, which the demo does not."
  def check_stages, do: @checks

  @doc """
  The run that says where this task stands: the latest at its stage, or at Review a check started since the review
  agent last was and not done yet, in flight first, since that agent waits on it. Requires `runs` with their `role`.
  """
  def stage_run(%__MODULE__{runs: runs, stage: stage} = task) when is_list(runs) do
    stage_runs = for %Run{role: %Role{} = role} = run <- runs, works_stage?(task, role), do: run
    latest = Enum.max_by(stage_runs, &(&1.started_at || &1.inserted_at), DateTime, fn -> nil end)

    holding =
      for %Run{role: %Role{stage: check}} = run <- runs,
          stage == :review and check in @checks and Run.state(run) != :done,
          is_nil(latest) or DateTime.after?(run.started_at, latest.started_at),
          do: run

    Enum.find(holding, &Run.running?/1) || List.first(holding) || latest
  end

  # A merge GitHub has not answered in this long is one whose caller died, so another can be started.
  @merge_claim_seconds 60

  @doc """
  Where `task` stands in Finalize: `:not_ready` until a teammate marks it ready, then `:ready`, `:merging`
  while a merge waits on GitHub, `:refused` after GitHub turned the last one down, and `:merged`.
  """
  def finalize_state(%__MODULE__{merged_at: %DateTime{}}), do: :merged
  def finalize_state(%__MODULE__{marked_ready_at: nil}), do: :not_ready

  def finalize_state(%__MODULE__{} = task) do
    cond do
      merge_claimed?(task.merge_started_at) -> :merging
      is_binary(task.merge_error) -> :refused
      true -> :ready
    end
  end

  @doc "How long a merge claim holds, for the query that takes one."
  def merge_claim_seconds, do: @merge_claim_seconds

  @doc "True when Review's demo recorder has a video on disk for `task`."
  def demo_recorded?(%__MODULE__{} = task, platform \\ nil) do
    File.regular?(Path.join(platform_folder(task, "demo", platform), "demo.webm"))
  end

  @doc """
  The siblings a child of a split builds on that will never merge: `{canceled, removed}`, the canceled
  ones by identifier and those deleted, task and all, as `child N`. Needs the siblings' issues.
  """
  def split_blockers(%__MODULE__{builds_on: builds_on}, siblings) do
    by_position = Map.new(siblings, &{&1.split_position, &1})

    canceled =
      for position <- builds_on,
          %__MODULE__{issue: %Issue{completed_at: nil, state: state} = issue} <- [by_position[position]],
          state == :canceled,
          do: issue.identifier

    {canceled, for(position <- builds_on, not Map.has_key?(by_position, position), do: "child #{position}")}
  end

  def stage_label(%__MODULE__{stage: :custom, custom_stage: name}), do: name
  def stage_label(%__MODULE__{stage: stage}), do: stage_label(stage)
  def stage_label({:custom, name}) when is_binary(name), do: name
  def stage_label(:plan), do: "Plan"
  def stage_label(:engineer), do: "Implement"
  def stage_label(:review), do: "Review"
  def stage_label(:finalize), do: "Finalize"
  def stage_label(:merged), do: "Merged"
  def stage_label(:split), do: "Split"
  def stage_label(:custom), do: "Custom stage"
  def stage_label(_other), do: nil

  def cast_stage(stage) when is_atom(stage) do
    if stage in @stages, do: {:ok, stage}, else: :error
  end

  def cast_stage(stage) when is_binary(stage) do
    found = Enum.find(@stages, fn s -> Atom.to_string(s) == stage end)
    if found, do: {:ok, found}, else: :error
  end

  def cast_stage(_other), do: :error

  # A child waits only on siblings before it, so the order it is listed in is an order it can run in.
  @doc """
  Where a platform's QA or demo keeps `folder` in the task's scratch folder: web's where a task with one platform
  always kept it, and iOS's and Android's in a folder of their own under it.
  """
  def platform_folder(%__MODULE__{scratch_path: scratch}, folder, platform) when platform in [nil, :web],
    do: Path.join(scratch, folder)

  def platform_folder(%__MODULE__{scratch_path: scratch}, folder, platform),
    do: Path.join([scratch, folder, "#{platform}"])

  @doc "Every platform a task can span, hardest first."
  def platforms, do: [:ios, :android, :web]

  @doc "The hardest of `platforms`: iOS or Android need the Mac, so either goes before web."
  def hardest_platform(platforms) when is_list(platforms), do: Enum.find([:ios, :android, :web], :web, &(&1 in platforms))

  @doc "The platform the task's engineer, and every agent but a platform's QA and demo, works in."
  def sandbox_platform(%__MODULE__{sandbox_platform: nil}), do: :web
  def sandbox_platform(%__MODULE__{sandbox_platform: platform}), do: platform

  @doc "The task's platforms in the order Rail shows them: web, then iOS, then Android."
  def ordered_platforms(%__MODULE__{platforms: platforms}), do: Enum.filter([:web, :ios, :android], &(&1 in platforms))

  defp validate_builds_on(changeset) do
    position = get_field(changeset, :split_position)

    validate_change(changeset, :builds_on, fn :builds_on, builds_on ->
      if is_integer(position) and Enum.all?(builds_on, &(&1 in 1..(position - 1)//1)),
        do: [],
        else: [builds_on: "must name only earlier children"]
    end)
  end

  # A custom stage names which, and no other stage keeps a name from one it left.
  defp validate_custom_stage(changeset) do
    if get_field(changeset, :stage) == :custom,
      do: validate_required(changeset, [:custom_stage]),
      else: put_change(changeset, :custom_stage, nil)
  end

  defp merge_claimed?(%DateTime{} = started), do: DateTime.diff(DateTime.utc_now(), started) < @merge_claim_seconds
  defp merge_claimed?(nil), do: false

  defp maybe_put_project_id(changeset, nil), do: changeset
  defp maybe_put_project_id(changeset, project_id), do: put_change(changeset, :project_id, project_id)
end
