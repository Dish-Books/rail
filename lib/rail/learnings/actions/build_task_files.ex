defmodule Rail.Learnings.Actions.BuildTaskFiles do
  @moduledoc """
  Lays out what a curator reads about one task: ticket, plan, findings, questions, rules, observations, transcripts
  and, once there is a pull request, the code people changed after Review.
  """

  import Ecto.Query
  import Rail.Learnings.Utils.BuildRulesFile

  alias Rail.GitHub.Client, as: GitHub
  alias Rail.Issues.Schemas.Issue
  alias Rail.Learnings.Schemas.Observation
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools

  @doc """
  `task`'s files as `{name, content}`, each name relative to the folder the curator reads them in.
  """
  def build_task_files(%Task{} = task) do
    %Task{issue: %Issue{} = issue} = task = Repo.preload(task, [:project, :issue])
    runs = Pipeline.list_runs(task_id: task.id, include_cleaned_up: true, preload: :role)

    plan =
      case Pipeline.read_plan(task) do
        %Round{plan: content, approved_at: %DateTime{}} when is_binary(content) -> [{"plan.md", content}]
        _unapproved -> []
      end

    [{"ticket.md", "# #{issue.identifier} #{issue.title}\n\n#{issue.description}\n"}] ++
      plan ++
      [
        {"findings.md", findings_file(task)},
        {"questions.md", questions_file(task)},
        {"rules.md", build_rules_file(task.project)},
        {"observations.md", observations_file(task)}
      ] ++ Enum.map(runs, &transcript/1) ++ compare(task, runs)
  end

  defp findings_file(%Task{} = task) do
    findings = task |> Pipeline.list_findings() |> Repo.preload(:decided_by)

    "# Every finding on this task, with who decided it\n\n" <> Enum.map_join(findings, "\n", &finding_entry/1)
  end

  defp finding_entry(%Finding{decided_by: decided_by} = finding) do
    who = if decided_by, do: decided_by.name || decided_by.login, else: "nobody"

    """
    ## Round #{finding.round}, #{finding.kind}: #{finding.title}

    Recommended: #{finding.recommendation}. Decided: #{finding.decision || "not decided"} by #{who}. Status: #{finding.status}.#{rule_note(finding)}

    Rule: #{finding.rule}

    #{finding.problem}

    Fix: #{finding.fix}
    """
  end

  defp rule_note(%Finding{suppressed_by_id: id}) when is_binary(id), do: " Suppressed by rule #{id}."
  defp rule_note(%Finding{rule_id: id}) when is_binary(id), do: " Raised from rule #{id}."
  defp rule_note(%Finding{}), do: ""

  defp questions_file(%Task{} = task) do
    questions = task |> Pipeline.list_questions(order_by: [asc: :inserted_at]) |> Repo.preload(:answered_by)

    entries =
      Enum.map(questions, fn %Question{} = question ->
        who =
          cond do
            question.answered_by_rail -> "Rail, from a past answer"
            question.answered_by -> question.answered_by.name || question.answered_by.login
            true -> "nobody"
          end

        "## #{question.prompt}\n\n#{question.status}, answered by #{who}: #{question.answer}\n"
      end)

    "# Every question an agent asked on this task\n\n" <> Enum.join(entries, "\n")
  end

  defp observations_file(%Task{id: task_id}) do
    observations =
      Repo.all(from o in Observation, where: o.task_id == ^task_id, order_by: [asc: o.inserted_at, asc: o.id])

    entries =
      Enum.map(observations, fn %Observation{} = observation ->
        excerpt = if observation.excerpt, do: "\n\n```\n#{observation.excerpt}\n```", else: ""
        "## #{observation.id} · #{Observation.source_label(observation.source_kind)}\n\n#{observation.text}#{excerpt}\n"
      end)

    "# Already recorded for this task\n\n" <> Enum.join(entries, "\n")
  end

  defp transcript(%Run{role: %{stage: stage, cli: cli}} = run) do
    lines = run |> Pipeline.list_run_events() |> Enum.map(& &1.line)
    logs = cli |> Tools.parse_stream(lines) |> Map.fetch!(:logs)

    {"transcripts/#{stage}-#{run.id}.md", Enum.join(logs, "\n")}
  end

  defp compare(%Task{pr_number: number, project: %Project{} = project}, runs) when is_integer(number) do
    base =
      runs
      |> Enum.filter(&(&1.role.stage == :review_lead and is_binary(&1.stage_fingerprint_head_sha)))
      |> List.last()

    with %Run{stage_fingerprint_head_sha: base_sha} <- base,
         {:ok, %{"files" => files}} <-
           GitHub.with_installation_token(project.github_installation_id, &compare_to_head(&1, project, number, base_sha)) do
      patches = Enum.map(files, &"--- #{&1["filename"]}\n#{&1["patch"]}\n")
      [{"compare.diff", Enum.join(patches, "\n")}]
    else
      _no_compare -> []
    end
  end

  defp compare(%Task{}, _runs), do: []

  defp compare_to_head(token, %Project{} = project, number, base_sha) do
    with {:ok, %{"head" => %{"sha" => head_sha}}} <- GitHub.get_pull_request(token, project.github_repo, number),
         do: GitHub.compare_commits(token, project.github_repo, base_sha, head_sha)
  end
end
