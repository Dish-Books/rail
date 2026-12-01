defmodule Rail.Pipeline.Actions.ReadReports do
  @moduledoc """
  Reads the reports the engineer, QA, the code reviewer and CodeRabbit saved for the round a task is in.
  """

  alias Rail.Pipeline.Schemas.Task

  # QA's for iOS and Android come after web's.
  @roles [:engineer, :qa, :qa_ios, :qa_android, :review, :coderabbit]

  @doc """
  Returns `task`'s reports as a keyword list of `role: report`, in the order the roles work, leaving out a role
  that has saved none. QA for iOS and Android report as `:qa_ios` and `:qa_android`.
  """
  def read_reports(%Task{scratch_path: scratch_path}) do
    for role <- @roles,
        {:ok, report} <- [File.read(Path.join([scratch_path, "reports", "#{String.replace("#{role}", "_", "-")}.md"]))],
        do: {role, String.trim(report)}
  end
end
