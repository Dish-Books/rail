defmodule Rail.Pipeline.Actions.CreatePlanComment do
  @moduledoc """
  Saves a comment on the Plan step's output, unsent, for the person writing it. A design comment is only for the
  picked option, a ticket or plan comment only once that document is saved, one on the next round's plan only while
  it waits on approval, one on a custom stage's output only while the task is at that stage with its file saved, naming
  that stage, and any comment only while the run can take a message, as typing in its chat can.
  """

  import Ecto.Query
  import Rail.Pipeline.Utils.BroadcastPlanComments
  import Rail.Pipeline.Utils.CommentImages

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DocumentVersion
  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Scope

  @doc """
  Saves `attrs` as the scope user's comment on the task of the Plan `run`.

  Returns `{:ok, comment}`, `{:error, changeset}`, or `{:error, reason}` when the run cannot be messaged, the
  design has no pick or the comment is not on it, or the ticket or plan it is on is not saved.

  `images` are the `%{name:, data:}` pictures from the comment's box, saved in the task's attachments folder; with
  any, the body may be blank.
  """
  def create_plan_comment(%Scope{user: %{id: user_id}}, %Run{} = run, attrs, images \\ []) do
    changeset = %PlanComment{user_id: user_id} |> with_comment_images(images) |> PlanComment.changeset(attrs)

    with %Run{} = run <- Repo.get(Run, run.id),
         true <- Run.can_chat?(run) || {:error, :chat_unavailable},
         %Task{} = task <- Task |> Repo.get!(run.task_id) |> Repo.preload(:issue),
         :ok <- validate_target(task, changeset),
         :ok <- validate_run(run, changeset),
         stage = if(Ecto.Changeset.get_field(changeset, :target) == :output, do: task.custom_stage),
         {:ok, changeset} <- put_comment_images(changeset, task, images),
         {:ok, comment} <-
           changeset
           |> Ecto.Changeset.change(
             task_id: run.task_id,
             custom_stage: stage,
             document_version_id: version_id(task, changeset)
           )
           |> Repo.insert() do
      broadcast_plan_comments(run.task_id, user_id)
      {:ok, comment}
    else
      nil -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp version_id(%Task{} = task, changeset) do
    case Ecto.Changeset.get_field(changeset, :target) do
      :design -> nil
      :fix_plan -> latest_version(task, :fix_plan, dynamic([v], v.round == ^Pipeline.read_fix_plan(task).round))
      :output -> latest_version(task, :output, dynamic([v], v.custom_stage == ^task.custom_stage))
      target -> latest_version(task, target, dynamic(true))
    end
  end

  defp latest_version(%Task{id: task_id, project_id: project_id}, target, where) do
    Repo.one(
      from v in DocumentVersion,
        where: v.task_id == ^task_id and v.project_id == ^project_id and v.target == ^target,
        where: ^where,
        order_by: [desc: v.inserted_at, desc: v.id],
        limit: 1,
        select: v.id
    )
  end

  defp validate_target(%Task{} = task, %Ecto.Changeset{valid?: true} = changeset) do
    case Ecto.Changeset.get_field(changeset, :target) do
      :design ->
        validate_pick(task, Ecto.Changeset.get_field(changeset, :option_key))

      :ticket ->
        if Pipeline.read_plan(task), do: :ok, else: {:error, :no_ticket}

      :plan ->
        if match?(%Round{plan: plan} when is_binary(plan), Pipeline.read_plan(task)), do: :ok, else: {:error, :no_plan}

      :fix_plan ->
        if match?(%FixPlan{plan: plan, approved_at: nil} when is_binary(plan), Pipeline.read_fix_plan(task)),
          do: :ok,
          else: {:error, :no_fix_plan}

      :output ->
        if task.stage == :custom and Enum.any?(Pipeline.read_stage_outputs(task), &(&1.name == task.custom_stage)),
          do: :ok,
          else: {:error, :no_output}
    end
  end

  defp validate_target(_task, changeset), do: {:error, changeset}

  defp validate_run(%Run{} = run, changeset) do
    with :output <- Ecto.Changeset.get_field(changeset, :target),
         %Run{role: %Role{} = role, task: %Task{} = task} <- Repo.preload(run, [:role, :task]),
         false <- Task.works_stage?(task, role) do
      {:error, :no_output}
    else
      _other_target_or_its_run -> :ok
    end
  end

  defp validate_pick(%Task{} = task, key) do
    case Pipeline.read_design(task) do
      %{picked: ^key} -> :ok
      %{picked: picked} when is_binary(picked) -> {:error, :not_the_pick}
      _no_pick -> {:error, :design_not_picked}
    end
  end
end
