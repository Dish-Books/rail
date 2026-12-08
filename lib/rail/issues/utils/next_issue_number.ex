defmodule Rail.Issues.Utils.NextIssueNumber do
  @moduledoc """
  The number a new issue in a project is filed under: one past the highest the project has. Two issues drawn at once
  get the same one, and the unique index on a project's numbers turns the second away for
  `Rail.Issues.create_issue/3` to draw again.
  """

  import Ecto.Query

  alias Rail.Issues.Schemas.Issue
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  def next_issue_number(%Project{id: project_id}) do
    Repo.one(from i in Issue, where: i.project_id == ^project_id, select: coalesce(max(i.number), 0) + 1)
  end
end
