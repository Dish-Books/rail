defmodule Rail.Pipeline.Utils.TaskDocumentFiles do
  @moduledoc false

  import Ecto.Query

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.QaCheck
  alias Rail.Pipeline.Schemas.QaChecklist
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @fix_plan_fields [
    :round,
    :head,
    :plan,
    :covered_keys,
    :covered_titles,
    :covered_comments,
    :record_demo,
    :title,
    :description,
    :design_changed,
    :base_conflicts,
    :version,
    :saved_at,
    :approved_by,
    :approved_at
  ]

  @doc """
  `task`'s reports, Review passes, fix plan, custom stage outputs and QA checklists as the turn files agents read them
  from in its scratch folder, each `%{path:, data:, mode:}`.
  """
  def task_document_files(%Task{scratch_path: scratch} = task) do
    %Task{issue: %Issue{identifier: identifier}} = task = Repo.preload(task, :issue)

    reports =
      for {role, body} <- Pipeline.read_reports(task),
          do: {Path.join([scratch, "reports", "#{String.replace("#{role}", "_", "-")}.md"]), body <> "\n"}

    outputs =
      for %{position: position, name: name, markdown: markdown} <- Pipeline.read_stage_outputs(task) do
        slug = name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/u, "-") |> String.trim("-")
        {Path.join([scratch, "stages", "#{position}-#{slug}.md"]), markdown <> "\n"}
      end

    checklists =
      for %QaChecklist{platform: platform, checks: checks} <-
            Repo.all(from c in QaChecklist, where: c.task_id == ^task.id and c.project_id == ^task.project_id),
          do:
            {Path.join(Task.platform_folder(task, "qa", platform), "checklist.json"),
             Jason.encode!(%{checks: Enum.map(checks, &check/1)})}

    for {path, data} <- reports ++ review_files(task, identifier) ++ outputs ++ checklists,
        do: %{path: path, data: data, mode: 0o644}
  end

  defp review_files(%Task{scratch_path: scratch} = task, identifier) do
    passes =
      case Pipeline.read_review(task) do
        [] -> []
        passes -> [{Path.join([scratch, "reviews", "#{identifier}.json"]), Jason.encode!(%{passes: passes})}]
      end

    fix_plan =
      for %FixPlan{} = fix_plan <- [Pipeline.read_fix_plan(task)],
          do: {Path.join([scratch, "fix_plans", "#{identifier}.json"]), fix_plan_json(fix_plan)}

    passes ++ fix_plan
  end

  defp fix_plan_json(%FixPlan{} = fix_plan) do
    fix_plan
    |> Map.take(@fix_plan_fields)
    |> Map.put(:findings, Enum.map(fix_plan.findings, &Map.take(&1, [:key, :title])))
    |> Map.put(:comments, Enum.map(fix_plan.comments, &Map.take(&1, [:number, :kind, :place, :text, :images])))
    |> Jason.encode!(pretty: true)
  end

  defp check(%QaCheck{} = check), do: Map.take(check, [:key, :title, :group, :criterion, :outcome, :note, :carried])
end
