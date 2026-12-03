defmodule Rail.Pipeline.Actions.GetFindingEvidence do
  @moduledoc """
  One file a finding attached, found by the finding's key and the piece's place in its list, so the object
  served is the row's and never a request's; what the file holds picks how it is served, since an agent wrote it.
  """

  import Rail.Pipeline.Utils.QaEvidenceKind

  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.FindingEvidence
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Storage

  @doc """
  Returns `{:ok, %{path:, body:, kind:}}`, the file's path in the QA folder, what it holds and `:screenshot`, `:pdf`,
  `:text` or `:file`, for piece `index` of `task`'s finding `key`, or `{:error, :not_found}`.
  """
  def get_finding_evidence(%Task{id: task_id}, key, index) do
    with {position, ""} when position >= 0 <- Integer.parse(to_string(index)),
         %Finding{evidence: evidence} <- Repo.get_by(Finding, task_id: task_id, key: key),
         %FindingEvidence{path: path} when is_binary(path) <- Enum.at(evidence, position),
         true <- FindingEvidence.confined?(path),
         {:ok, _content_type, body} <- Storage.get_object(FindingEvidence.object_key(task_id, path)) do
      {:ok, %{path: path, body: body, kind: qa_evidence_kind(path, body)}}
    else
      _missing -> {:error, :not_found}
    end
  end
end
