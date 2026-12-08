defmodule Rail.Pipeline.Schemas.Round do
  @moduledoc """
  One pass of a task from a plan through the engineer to its review, numbered from 1. Round 1's plan is the task's
  initial plan, with the ticket and the design option it is written for, and each later round's is the one the
  review before it wrote.
  """
  use Rail.Schema

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.ImplementationPlan
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Users.Schemas.User

  @primary_key {:id, UXID, autogenerate: true, prefix: "rnd"}
  schema "rounds" do
    field :number, :integer
    field :plan, :string
    field :plan_version, :integer, default: 0
    field :plan_saved_at, :utc_datetime_usec
    field :record_demo, :boolean, default: false
    field :ready_at, :utc_datetime_usec
    field :approved_at, :utc_datetime_usec
    field :base_head, :string
    field :head, :string
    field :reviewed_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec

    embeds_one :ticket, Ticket, primary_key: false, on_replace: :update do
      field :title, :string
      field :description, :string
      field :priority, Ecto.Enum, values: Issue.priorities()
      field :estimate, :integer
    end

    embeds_one :design, Design, primary_key: false, on_replace: :delete do
      field :key, :string
      field :title, :string
    end

    belongs_to :task, Task
    belongs_to :ready_by, User
    belongs_to :approved_by, User

    timestamps()
  end

  @doc """
  Builds a changeset for `task`'s round after `previous`, carrying its ticket and design forward, or its first
  round when `previous` is nil.
  """
  def changeset(%Task{id: task_id}, nil), do: build(%__MODULE__{task_id: task_id, number: 1})

  def changeset(%Task{id: task_id}, %__MODULE__{} = previous) do
    build(%__MODULE__{task_id: task_id, number: previous.number + 1, ticket: previous.ticket, design: previous.design})
  end

  @doc """
  Takes the round's next save from `attrs` as its next version: the `plan`, the `ticket`, the `design` option the
  plan is written for and whether it asks for a demo. A ticket field left out keeps what the last save set. Round 1
  needs its ticket and takes its plan when there is one, in the sections Rail lays a plan out by; a later round
  needs its plan. A save that changes none of them is no new version, so a plan sent to the tech leads stays sent.
  """
  def plan_changeset(%__MODULE__{number: number} = round, attrs) do
    round
    |> cast(attrs, [:plan, :record_demo])
    |> update_change(:plan, &trim/1)
    |> validate_plan_given()
    |> cast_embed(:ticket, with: &ticket_changeset/2, required: number == 1)
    |> cast_embed(:design, with: &cast(&1, &2, [:key, :title]))
    |> keep_same_design(round)
    |> validate_plan(number)
    |> next_version(round)
    |> unique_constraint([:task_id, :number])
  end

  @doc """
  Builds a changeset taking `issue` as the round's ticket, for a task whose workflow turned Product off.
  """
  def issue_ticket_changeset(round_or_changeset, %Issue{} = issue) do
    ticket = %__MODULE__.Ticket{
      title: issue.title,
      description: issue.description || "",
      priority: issue.priority,
      estimate: issue.estimate
    }

    round_or_changeset |> change() |> put_embed(:ticket, ticket)
  end

  @doc """
  Builds a changeset marking the round's plan sent to a tech lead by `user_id`, which is nil when Rail sent it.
  A plan already sent keeps who sent it and when.
  """
  def ready_changeset(%__MODULE__{ready_at: %DateTime{}} = round, _user_id), do: change(round)

  def ready_changeset(%__MODULE__{} = round, user_id),
    do: change(round, ready_at: DateTime.utc_now(), ready_by_id: user_id)

  @doc """
  Builds a changeset taking the round's plan back from the tech leads, for a change that leaves what was sent out
  of date.
  """
  def unsent_changeset(%__MODULE__{} = round), do: change(round, ready_at: nil, ready_by_id: nil)

  @doc """
  Builds a changeset marking the round approved by `user_id`, which is nil when Rail approved it.
  """
  def approve_changeset(%__MODULE__{} = round, user_id) do
    change(round, approved_at: DateTime.utc_now(), approved_by_id: user_id)
  end

  @doc """
  Builds a changeset taking round 1 back to a plan waiting to be started or approved, for Back to Plan. Its ticket,
  plan and design stay.
  """
  def return_to_plan_changeset(%__MODULE__{} = round) do
    change(round,
      approved_at: nil,
      approved_by_id: nil,
      ready_at: nil,
      ready_by_id: nil,
      base_head: nil,
      head: nil,
      reviewed_at: nil,
      finished_at: nil
    )
  end

  @doc """
  Where the round stands: `:planning` with no plan saved, `:waiting` on approval, `:working` once approved,
  `:reviewed` once its review is saved, or `:finished`.
  """
  def state(%__MODULE__{finished_at: %DateTime{}}), do: :finished
  def state(%__MODULE__{reviewed_at: %DateTime{}}), do: :reviewed
  def state(%__MODULE__{approved_at: %DateTime{}}), do: :working
  def state(%__MODULE__{plan: plan}) when is_binary(plan), do: :waiting
  def state(%__MODULE__{}), do: :planning

  defp build(%__MODULE__{} = round) do
    round
    |> change()
    |> foreign_key_constraint(:task_id)
    |> unique_constraint([:task_id, :number])
  end

  defp ticket_changeset(ticket, attrs) do
    ticket
    |> cast(attrs, [:title, :description, :priority, :estimate])
    |> update_change(:title, &trim/1)
    |> update_change(:description, &trim/1)
    |> validate_required([:title, :description])
    |> validate_format(:title, ~r/\A[^\n]*\z/, message: "must be one line")
    |> validate_number(:estimate, greater_than_or_equal_to: 0, message: "must be zero or more")
  end

  defp validate_plan_given(changeset) do
    case fetch_change(changeset, :plan) do
      {:ok, nil} -> add_error(changeset, :plan, "can't be blank")
      _given_or_left_out -> changeset
    end
  end

  defp trim(nil), do: nil
  defp trim(text), do: String.trim(text)

  defp validate_plan(changeset, 1) do
    changeset
    |> validate_format(:plan, ~r/\A## Implementation plan\s*(\n|\z)/,
      message: "must open with the `## Implementation plan` heading"
    )
    |> ImplementationPlan.validate_structure(:plan)
  end

  defp validate_plan(changeset, _later), do: validate_required(changeset, [:plan])

  defp keep_same_design(%Ecto.Changeset{} = changeset, %__MODULE__{design: %__MODULE__.Design{} = design}) do
    case fetch_change(changeset, :design) do
      {:ok, %Ecto.Changeset{} = given} ->
        if apply_changes(given) == design, do: delete_change(changeset, :design), else: changeset

      _unchanged_or_cleared ->
        changeset
    end
  end

  defp keep_same_design(%Ecto.Changeset{} = changeset, %__MODULE__{}), do: changeset

  defp next_version(%Ecto.Changeset{changes: changes} = changeset, %__MODULE__{}) when changes == %{}, do: changeset

  defp next_version(%Ecto.Changeset{} = changeset, %__MODULE__{} = round),
    do:
      change(changeset,
        plan_version: round.plan_version + 1,
        plan_saved_at: DateTime.utc_now(),
        ready_at: nil,
        ready_by_id: nil
      )
end
