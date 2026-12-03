defmodule Rail.Pipeline.Utils.EvidenceFiles do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.FindingEvidence
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Storage

  @max_bytes 10 * 1_048_576

  @doc """
  The files `task`'s findings attached, as turn files at `qa/evidence/<finding>/<n>-<file>` from Rail's bucket.
  """
  def evidence_files(%Task{id: task_id, scratch_path: scratch_path}) do
    paths =
      for %Finding{evidence: evidence} <- Repo.all(from f in Finding, where: f.task_id == ^task_id, order_by: f.id),
          %FindingEvidence{path: "evidence/" <> _rest = path} <- evidence,
          FindingEvidence.confined?(path),
          uniq: true,
          do: path

    for path <- paths,
        {:ok, _content_type, data} <- [Storage.get_object(FindingEvidence.object_key(task_id, path))],
        byte_size(data) <= @max_bytes,
        do: %{path: Path.join([scratch_path, "qa", path]), data: data, mode: 0o644}
  end
end
