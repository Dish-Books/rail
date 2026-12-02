defmodule Rail.Pipeline.Utils.RemoveTaskFiles do
  @moduledoc """
  Removes what a task keeps on disk, its checkout and its scratch folder, and the documents its agents saved.
  """

  import Ecto.Query

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.DemoBeat
  alias Rail.Pipeline.Schemas.DesignOption
  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.QaChecklist
  alias Rail.Pipeline.Schemas.QaShot
  alias Rail.Pipeline.Schemas.Report
  alias Rail.Pipeline.Schemas.ReviewPass
  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Pipeline.Schemas.StageOutput
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Schemas.TaskAttachment
  alias Rail.Pipeline.Workers.DeleteObjects
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  @doc """
  Removes `task`'s checkout and scratch folder, whichever of them exist, and its reports, Review passes, fix plan,
  stage outputs, QA checklists, design options, attachments, screens, QA shots and demos, and queues the delete of
  its objects in Rail's bucket.
  """
  def remove_task_files(%Task{} = task) do
    for schema <- [Report, ReviewPass, FixPlan, StageOutput, QaChecklist, DesignOption, TaskAttachment],
        do: Repo.delete_all(from(row in schema, where: row.task_id == ^task.id and row.project_id == ^task.project_id))

    for schema <- [Screen, QaShot, Demo, DemoBeat],
        do: Repo.delete_all(from(row in schema, where: row.task_id == ^task.id))

    {:ok, _job} = %{prefixes: ["tasks/#{task.id}/"]} |> DeleteObjects.new() |> Oban.insert()

    project = Repo.get(Project, task.project_id)

    if project do
      if is_binary(task.checkout_path) and task.checkout_path != "", do: Git.remove_task_checkout(project, task)

      remove_scratch_files(task)
    end

    :ok
  end

  defp remove_scratch_files(%Task{scratch_path: scratch_dir}) do
    if is_binary(scratch_dir) and File.exists?(scratch_dir) do
      File.rm_rf!(scratch_dir)
    end
  end
end
