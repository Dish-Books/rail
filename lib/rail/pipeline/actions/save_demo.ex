defmodule Rail.Pipeline.Actions.SaveDemo do
  @moduledoc """
  Checks the write-up the demo recorder saved, keeps it on the task's demo, stops the recording and queues its
  encode. A demo on iOS or Android stops its device's recording and brings it in as frames, so the same encode makes
  its WebM. Saving is how the recorder says the take is over, so the encode does not wait for the Review run.
  """

  import Ecto.Changeset

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Workers.EncodeDemo
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Saves `attrs` as `task`'s demo write-up, for the platform of `os_process`, the recorder's, and queues the encode of
  a take not yet encoded. Returns `{:ok, demo}` or `{:error, changeset}`.
  """
  def save_demo(%Task{} = task, attrs, os_process \\ nil) when is_map(attrs) do
    platform =
      if match?(%OsProcess{platform: platform} when platform in [:ios, :android], os_process),
        do: os_process.platform,
        else: :web

    with {:ok, %Demo{} = write_up} <- %Demo{} |> Demo.changeset(attrs) |> apply_action(:insert) do
      head = if Task.checkout_present?(task), do: Git.branch_fingerprint(task)[:head_sha]
      earlier = Pipeline.get_demo(task, platform)

      directory =
        if platform == :web,
          do: Tools.stop_browser_recording(task),
          else: stop_device(task, os_process, earlier)

      {:ok, demo} =
        Repo.insert(
          %{write_up | task_id: task.id, platform: platform, commit: head, take_started_at: nil},
          on_conflict: {:replace, [:title, :summary, :not_shown, :commit, :take_started_at, :updated_at]},
          conflict_target: [:task_id, :platform],
          returning: true
        )

      if is_binary(directory) or not match?(%Demo{video: "" <> _key}, earlier),
        do: {:ok, _job} = %{task_id: task.id, platform: platform} |> EncodeDemo.new() |> Oban.insert()

      Pipeline.broadcast_output_saved(task)

      {:ok, demo}
    end
  end

  defp stop_device(%Task{} = task, %OsProcess{platform: platform} = os_process, earlier) do
    folder = Task.platform_folder(task, "demo", platform)
    video = Path.join(folder, "take.mp4")

    with %Demo{take_started_at: %DateTime{}} <- earlier,
         {:ok, _stopped} <- Tools.run_device(os_process, "record-stop", file: video),
         :ok <- Tools.fetch_scratch_file(task, video, platform: platform),
         :ok <- Tools.extract_recording_frames(video, folder) do
      folder
    else
      _none_or_lost -> nil
    end
  end
end
