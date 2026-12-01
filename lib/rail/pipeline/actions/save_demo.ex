defmodule Rail.Pipeline.Actions.SaveDemo do
  @moduledoc """
  Checks the write-up the demo recorder saved, writes it where `read_demo/2` reads it, stops the recording
  and queues its encode. A demo on iOS or Android stops its device's recording and brings it in as frames, so the
  same encode makes its WebM. Saving is how the recorder says the take is over, so the encode does not wait for
  the Review run, which goes on long after the demo.
  """

  import Ecto.Changeset
  import Rail.Pipeline.Utils.WriteScratchFile

  alias Rail.Git
  alias Rail.Issues.Schemas.Issue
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
    %Task{issue: %Issue{identifier: identifier}} = task = Repo.preload(task, :issue)

    platform =
      if match?(%OsProcess{platform: platform} when platform in [:ios, :android], os_process), do: os_process.platform

    folder = Task.platform_folder(task, "demo", platform)

    with {:ok, %Demo{} = demo} <- %Demo{} |> Demo.changeset(attrs) |> apply_action(:insert) do
      head = if Task.worktree_present?(task), do: Git.branch_fingerprint(task)[:head_sha]
      body = %{title: demo.title, summary: demo.summary, not_shown: demo.not_shown, commit: head}

      write_scratch_file(Path.join(folder, "#{identifier}.json"), Jason.encode!(body, pretty: true))
      directory = if platform, do: stop_device(task, os_process, folder), else: Tools.stop_browser_recording(task)

      # The encode publishes to the issue, so a take already encoded gets a new write-up and nothing else; with
      # no video yet the encode still runs, to say why there is none.
      if is_binary(directory) or not Task.demo_recorded?(task, platform),
        do: {:ok, _job} = %{task_id: task.id, platform: platform} |> EncodeDemo.new() |> Oban.insert()

      Pipeline.broadcast_output_saved(task)

      {:ok, %{demo | commit: head}}
    end
  end

  # What the device recorded comes in as frames beside its captions; a take never started, or lost, leaves none.
  defp stop_device(%Task{} = task, %OsProcess{} = os_process, folder) do
    video = Path.join(folder, "take.mp4")

    with true <- File.exists?(Path.join(folder, "take.json")),
         {:ok, _stopped} <- Tools.run_device(os_process, "record-stop", file: video),
         :ok <- Tools.fetch_scratch_file(task, video, platform: os_process.platform),
         :ok <- Tools.extract_recording_frames(video, folder) do
      File.rm(Path.join(folder, "take.json"))
      folder
    else
      _none_or_lost ->
        File.rm(Path.join(folder, "take.json"))
        nil
    end
  end
end
