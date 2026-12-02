defmodule Rail.Pipeline.Utils.QaPictureFiles do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.QaShot
  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Storage

  @doc """
  The pictures QA saved on `task`, its screen states' latest shots and every `qa_shot`, as turn files at their paths
  in the QA folder, read from Rail's bucket. A picture the bucket no longer has is left out.
  """
  def qa_picture_files(%Task{id: task_id, scratch_path: scratch} = task) do
    files =
      Repo.all(from(s in Screen, where: s.task_id == ^task_id, select: s.file)) ++
        Repo.all(from(s in QaShot, where: s.task_id == ^task_id, select: s.file))

    files
    |> Elixir.Task.async_stream(&{&1, Storage.get_object(Task.qa_picture_key(task, &1))},
      max_concurrency: 8,
      timeout: to_timeout(minute: 1)
    )
    |> Enum.flat_map(fn
      {:ok, {file, {:ok, _type, data}}} -> [%{path: Path.join([scratch, "qa", file]), data: data, mode: 0o644}]
      {:ok, {_file, {:error, :not_found}}} -> []
    end)
  end
end
