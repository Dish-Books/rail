defmodule Rail.Pipeline.Actions.SaveScreen do
  @moduledoc """
  Keeps a shot an explorer took of one screen state, its picture in Rail's bucket, stamped with HEAD's commit, the time
  and the task's current round, which are Rail's to say. A state keeps only its latest shot, so a retake deletes the
  picture before it.
  """

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Workers.DeleteObjects
  alias Rail.Repo
  alias Rail.Storage

  @doc """
  Saves `picture`, a JPEG at `file` under `screens/<key>/` in `task`'s QA folder, or its `platform`'s folder there for
  iOS and Android, as the shot of the screen state `key` reading `label`, taken in `browser`. Returns `{:ok, screen}`
  with the commit and round it was taken on, or the bucket's `{:error, reason}`.
  """
  def save_screen(%Task{} = task, %{key: key, label: label, file: file, picture: picture} = attrs) do
    head = if Task.checkout_present?(task), do: Git.branch_fingerprint(task)[:head_sha]
    platform = if attrs[:platform] in [:ios, :android], do: attrs[:platform], else: :web

    round =
      case Pipeline.read_plan(task) do
        %Round{number: number} -> number
        nil -> 0
      end

    with :ok <- Storage.put_object(Task.qa_picture_key(task, file), "image/jpeg", picture) do
      earlier = Repo.get_by(Screen, task_id: task.id, platform: platform, key: key)

      {:ok, screen} =
        %Screen{task_id: task.id}
        |> Screen.changeset(%{
          platform: platform,
          key: key,
          label: label,
          file: file,
          browser: attrs[:browser],
          commit: head,
          taken_at: DateTime.utc_now(),
          round: round
        })
        |> Repo.insert(
          on_conflict: {:replace, [:label, :file, :browser, :commit, :taken_at, :round, :updated_at]},
          conflict_target: [:task_id, :platform, :key],
          returning: true
        )

      if match?(%Screen{file: earlier_file} when earlier_file != file, earlier),
        do: {:ok, _job} = %{prefixes: [Task.qa_picture_key(task, earlier.file)]} |> DeleteObjects.new() |> Oban.insert()

      Pipeline.broadcast_output_saved(task)

      {:ok, screen}
    end
  end
end
