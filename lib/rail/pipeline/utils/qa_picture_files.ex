defmodule Rail.Pipeline.Utils.QaPictureFiles do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.QaShot
  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  The pictures QA saved on `task`, its screen states' latest shots and every `qa_shot`, as turn files at their paths
  in the QA folder, each naming its object in Rail's bucket.
  """
  def qa_picture_files(%Task{id: task_id, scratch_path: scratch} = task) do
    files =
      Repo.all(from(s in Screen, where: s.task_id == ^task_id, select: s.file)) ++
        Repo.all(from(s in QaShot, where: s.task_id == ^task_id, select: s.file))

    for file <- files,
        do: %{path: Path.join([scratch, "qa", file]), object: Task.qa_picture_key(task, file), mode: 0o644}
  end
end
