defmodule Rail.Pipeline.Actions.ReadReports do
  @moduledoc """
  Reads the reports the engineer, QA, the code reviewer and CodeRabbit saved for the round a task is in.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Report
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Returns `task`'s reports as a keyword list of `role: report`, in the order the roles work, leaving out a role
  that has saved none. QA for iOS and Android report as `:qa_ios` and `:qa_android`.
  """
  def read_reports(%Task{id: task_id, project_id: project_id}) do
    saved =
      Repo.all(from r in Report, where: r.task_id == ^task_id and r.project_id == ^project_id, select: {r.role, r.body})

    for role <- Report.roles(), {^role, body} <- [List.keyfind(saved, role, 0)], do: {role, body}
  end
end
