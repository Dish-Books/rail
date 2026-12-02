defmodule RailTest.DocumentHelpers do
  @moduledoc """
  Arranges the documents a task's agents save, its reports, Review passes, fix plan, stage outputs and QA checklists,
  as the rows Rail keeps them in.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.QaChecklist
  alias Rail.Pipeline.Schemas.Report
  alias Rail.Pipeline.Schemas.ReviewPass
  alias Rail.Pipeline.Schemas.StageOutput
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Saves `body` as `role`'s report on `task`, `:qa_ios` and `:qa_android` for a platform's QA.
  """
  def put_report(%Task{} = task, role, body) do
    Repo.insert!(%Report{project_id: task.project_id, task_id: task.id, role: role, body: body},
      on_conflict: {:replace, [:body, :updated_at]},
      conflict_target: [:task_id, :role]
    )
  end

  @doc """
  Saves `passes` as `task`'s Review passes in place of those before, each a map with `round` and `saved_at` and
  optionally `head` and `finished_at`, dates as `DateTime` or ISO 8601.
  """
  def put_review(%Task{} = task, passes) do
    Repo.delete_all(from p in ReviewPass, where: p.task_id == ^task.id)

    for pass <- passes do
      pass = Map.new(pass, fn {key, value} -> {to_string(key), value} end)

      %ReviewPass{project_id: task.project_id, task_id: task.id}
      |> Ecto.Changeset.cast(pass, [:round, :saved_at, :head, :finished_at])
      |> Repo.insert!()
    end
  end

  @doc """
  Saves `attrs`, the fields of a fix plan with its `findings` and `comments`, as `task`'s fix plan in place of the one
  before.
  """
  def put_fix_plan(%Task{} = task, attrs) do
    Repo.delete_all(from f in FixPlan, where: f.task_id == ^task.id)

    %FixPlan{project_id: task.project_id, task_id: task.id}
    |> FixPlan.changeset(attrs)
    |> Repo.insert!()
  end

  @doc """
  Saves `markdown` as the output of the custom stage `name` at `position` on `task`.
  """
  def put_stage_output(%Task{} = task, position, name, markdown) do
    Repo.insert!(
      %StageOutput{project_id: task.project_id, task_id: task.id, position: position, name: name, markdown: markdown},
      on_conflict: {:replace, [:name, :markdown, :updated_at]},
      conflict_target: [:task_id, :position]
    )
  end

  @doc """
  Saves `checks`, as maps a QA pass lists, as `task`'s checklist for `platform`, web's by default.
  """
  def put_qa_checklist(%Task{} = task, checks, platform \\ :web) do
    %QaChecklist{project_id: task.project_id, task_id: task.id, platform: platform}
    |> QaChecklist.changeset(%{checks: checks})
    |> Repo.insert!(on_conflict: {:replace, [:checks, :updated_at]}, conflict_target: [:task_id, :platform])
  end
end
