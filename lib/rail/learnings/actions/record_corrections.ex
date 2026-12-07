defmodule Rail.Learnings.Actions.RecordCorrections do
  @moduledoc """
  Records the corrections a person sent as sightings for the curator, each source once, so a resend adds nothing.
  A rule comes of one only once a person approves the curator's proposal. An answer taken from the rule Rail
  suggested, or a Fix on a finding raised from a rule, is a sighting of that rule.
  """

  import Ecto.Query
  import Rail.Learnings.Utils.BroadcastLearningsChanged
  import Rail.Learnings.Utils.InsertObservations

  alias Rail.Learnings.Schemas.Learning
  alias Rail.Learnings.Schemas.Observation
  alias Rail.Pipeline.Schemas.DiffComment
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.FindingComment
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.ScreenComment
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Records `records`, diff, plan, screen and finding comments, Fix findings and answered questions
  of `task`, leaving out a comment of pictures alone. Returns `{:ok, observations}`, the sightings it added.
  """
  def record_corrections(%Task{id: task_id, project_id: project_id}, records) when is_list(records) do
    records = Enum.reject(records, &wordless?/1)
    suggested = suggested_answers(records)

    observations =
      insert_observations(project_id, Enum.map(records, &Map.put(observation(&1, suggested), :task_id, task_id)))

    if observations != [], do: broadcast_learnings_changed(project_id)
    {:ok, observations}
  end

  defp wordless?(%comment{body: body}) when comment in [DiffComment, ScreenComment, FindingComment, PlanComment],
    do: body in [nil, ""]

  defp wordless?(_record), do: false

  defp suggested_answers(records) do
    ids = for %Question{suggested_learning_id: id} <- records, is_binary(id), do: id

    from(l in Learning,
      where: l.id in ^ids,
      preload: [observations: ^from(o in Observation, where: o.source_kind == :answer)]
    )
    |> Repo.all()
    |> Map.new(&{&1.id, Learning.calculate_answer(&1, &1.observations)})
  end

  defp observation(%DiffComment{} = comment, _suggested) do
    %{
      source_kind: :diff_comment,
      source_id: comment.id,
      actor_id: comment.user_id,
      text: comment.body,
      excerpt: block(comment)
    }
  end

  defp observation(%ScreenComment{} = comment, _suggested) do
    %{
      source_kind: :screen_comment,
      source_id: comment.id,
      actor_id: comment.user_id,
      text: comment.body,
      excerpt: screen_line(comment)
    }
  end

  defp observation(%FindingComment{} = comment, _suggested) do
    %{
      source_kind: :finding_comment,
      source_id: comment.id,
      actor_id: comment.user_id,
      text: comment.body,
      excerpt: comment.quote
    }
  end

  defp observation(%PlanComment{target: :design, capture: capture} = comment, _suggested) do
    %{
      source_kind: :design_comment,
      source_id: comment.id,
      actor_id: comment.user_id,
      text: comment.body,
      excerpt: element_block(comment),
      capture: %{"html" => capture.html, "width" => capture.width, "height" => capture.height}
    }
  end

  defp observation(%PlanComment{target: target} = comment, _suggested) do
    %{
      source_kind: if(target == :ticket, do: :ticket_comment, else: :plan_comment),
      source_id: comment.id,
      actor_id: comment.user_id,
      text: comment.body,
      excerpt: comment.element_text
    }
  end

  defp observation(%Finding{} = finding, _suggested) do
    %{
      source_kind: if(finding.kind == :screen, do: :qa_finding, else: :review_finding),
      source_id: finding.id,
      actor_id: finding.decided_by_id,
      text: finding.title,
      excerpt: finding.problem,
      learning_id: finding.rule_id
    }
  end

  defp observation(%Question{} = question, suggested) do
    taken = question.suggested_learning_id && Map.get(suggested, question.suggested_learning_id) == question.answer

    %{
      source_kind: :answer,
      source_id: question.id,
      actor_id: question.answered_by_id,
      text: question.prompt,
      excerpt: question.answer,
      learning_id: if(taken, do: question.suggested_learning_id)
    }
  end

  defp block(%DiffComment{context_text: context}) when is_binary(context) and context != "", do: context
  defp block(%DiffComment{line_text: line}), do: line

  defp screen_line(%ScreenComment{commit: commit} = comment) when is_binary(commit),
    do: "#{comment.label} (#{comment.key}), shot on #{String.slice(commit, 0, 7)}"

  defp screen_line(%ScreenComment{} = comment), do: "#{comment.label} (#{comment.key})"

  defp element_block(%PlanComment{capture: %{html: html}}) do
    cut = if String.length(html) > 2_000, do: "\n<!-- Rail cut the element's HTML here, at 2,000 characters. -->"
    "```html\n#{clip(html)}#{cut}\n```"
  end

  defp clip(text), do: String.slice(text, 0, 2_000)
end
