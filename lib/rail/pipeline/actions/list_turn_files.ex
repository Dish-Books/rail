defmodule Rail.Pipeline.Actions.ListTurnFiles do
  @moduledoc false

  import Rail.Pipeline.Utils.AttachmentFiles
  import Rail.Pipeline.Utils.CiOutputFiles
  import Rail.Pipeline.Utils.CuratorFiles
  import Rail.Pipeline.Utils.DesignFiles
  import Rail.Pipeline.Utils.EvidenceFiles
  import Rail.Pipeline.Utils.QaPictureFiles
  import Rail.Pipeline.Utils.TaskDocumentFiles
  import Rail.Pipeline.Utils.TicketFiles

  alias Rail.Pipeline.Schemas.Task

  @doc """
  The files of `task`'s scratch folder an agent turn reads in its pod, as `%{path: path, data: binary, mode: mode}`,
  written from the rows and objects Rail keeps for the task: Rail's own disk is a cache a deploy wipes.
  """
  def list_turn_files(%Task{} = task) do
    Enum.concat([
      task_document_files(task),
      curator_files(task),
      qa_picture_files(task),
      design_files(task),
      attachment_files(task),
      ticket_files(task),
      evidence_files(task),
      ci_output_files(task)
    ])
  end
end
