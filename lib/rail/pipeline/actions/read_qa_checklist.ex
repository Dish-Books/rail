defmodule Rail.Pipeline.Actions.ReadQaChecklist do
  @moduledoc """
  Reads the checklist a QA pass is working to for its task and platform.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.QaChecklist
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Returns `{:ok, checklist}` for `task` on `platform`, web's by default, or `{:error, :qa_checklist_not_found}`
  when the pass has written none, which a caller marking a row off tells apart from a row not on it.
  """
  def read_qa_checklist(%Task{id: task_id, project_id: project_id}, platform \\ nil) do
    platform = platform || :web

    case Repo.one(
           from c in QaChecklist,
             where: c.task_id == ^task_id and c.project_id == ^project_id and c.platform == ^platform
         ) do
      %QaChecklist{} = checklist -> {:ok, checklist}
      nil -> {:error, :qa_checklist_not_found}
    end
  end
end
