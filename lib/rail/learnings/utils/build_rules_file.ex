defmodule Rail.Learnings.Utils.BuildRulesFile do
  @moduledoc """
  Lays out a project's rules as the file a pass reads and cites by id, each marked when it is already being promoted.
  """

  import Rail.Learnings.Utils.ListPromotions
  import Rail.Learnings.Utils.SearchLearnings

  alias Rail.Learnings.Schemas.Learning
  alias Rail.Projects.Schemas.Project

  @doc """
  Every active rule of `project`, as the rules file's content.
  """
  def build_rules_file(%Project{id: project_id, name: name}) do
    rules = search_learnings([project_id: project_id, statuses: [:active]], nil)
    promotions = list_promotions(project_id)
    entries = Enum.map(rules, &entry(&1, promotions[&1.id]))
    body = if entries == [], do: "There are no rules yet.\n", else: Enum.join(entries, "\n")

    "# The rules #{name} has learned\n\n" <> body
  end

  defp entry(%Learning{} = rule, promotion) do
    glob = if rule.path_glob, do: " · applies to `#{rule.path_glob}`", else: ""
    why = if rule.why, do: "\n\nWhy: #{rule.why}", else: ""
    promoted = if promotion, do: "\n\nAlready being promoted: #{describe_promotion(promotion)}", else: ""

    """
    ## #{rule.id} · #{Learning.kind_label(rule.kind)} · #{Learning.status_label(rule.status)}

    Roles: #{Learning.roles_label(rule)}#{glob}

    #{rule.rule}#{why}#{promoted}
    """
  end
end
