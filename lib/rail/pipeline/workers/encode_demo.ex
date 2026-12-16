defmodule Rail.Pipeline.Workers.EncodeDemo do
  @moduledoc """
  Encodes the take the demo recorder just saved, keeps the video in Rail's bucket for the panel, and publishes it on
  the issue and the pull request. One job per task and platform while one is queued or running, so a write-up saved
  twice encodes once; a demo on iOS or Android is encoded from its own folder, as the frames its device recording
  became. The frames are working files on Rail's disk, so a take a deploy wiped says it has to be recorded again.

  Each caption is spoken first, with Gemini's text-to-speech, and the voice-over is mixed into the video once it
  is encoded. A voiced take is timed by how long each line takes to say, each starting as its action lands, and a
  silent one by how long each caption takes to read. Where each landed in the video is written beside the moment
  it was said. What goes wrong is said in the demo recorder's conversation, where the human reads the run, since a
  demo that did not encode is not a reason to fail the review.
  """
  use Oban.Worker,
    queue: :issues,
    max_attempts: 2,
    unique: [keys: [:task_id, :platform], states: [:available, :scheduled, :executing, :retryable], period: :infinity]

  import Ecto.Query

  alias Rail.GitHub.Client, as: GitHub
  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.DemoBeat
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Roles.Schemas.Role
  alias Rail.Scope
  alias Rail.Storage
  alias Rail.Tools

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"task_id" => task_id} = args}) do
    platform = Map.get(%{"ios" => :ios, "android" => :android}, args["platform"], :web)

    case Repo.get(Task, task_id) do
      %Task{} = task -> encode(Repo.preload(task, :issue), platform)
      nil -> :ok
    end
  end

  defp encode(%Task{} = task, platform) do
    directory = Task.platform_folder(task, "demo", platform)

    if File.dir?(Path.join(directory, "frames")) do
      encoded(task, directory, platform)
    else
      say(
        task,
        "Nothing was recorded: the demo recorder never called demo_start, or Rail restarted during the take and its " <>
          "frames went with it. Record the demo again."
      )
    end

    Pipeline.broadcast_output_saved(task)
    :ok
  end

  defp encoded(%Task{} = task, directory, platform) do
    beats = Pipeline.list_demo_beats(task, platform)
    voice = voice_over(task, directory, beats)

    cuts =
      case Pipeline.get_demo(task, platform) do
        %Demo{cuts: cuts} -> cuts
        nil -> []
      end

    encoded =
      if voice,
        do: Tools.encode_recording(directory, Enum.zip_with(beats, voice, &{&1.recorded_ms, &2}), :spoken, cuts),
        else:
          Tools.encode_recording(directory, Enum.map(beats, &{&1.recorded_ms, DemoBeat.reading_ms(&1)}), :reading, cuts)

    case encoded do
      {:ok, video, video_times} ->
        timed(beats, video_times)
        if voice, do: voiced(task, directory, video_times)
        kept(task, platform, video)

      {:error, :nothing_recorded} ->
        say(task, "The browser painted no frames, so there is no demo to watch.")

      {:error, :no_ffmpeg} ->
        say(task, "The demo could not be encoded: ffmpeg is not installed on this machine.")

      {:error, {:encode_failed, output}} ->
        say(task, "The demo could not be encoded. ffmpeg said: #{tail(output)}")
    end
  end

  defp voice_over(%Task{}, _directory, []), do: nil

  defp voice_over(%Task{} = task, directory, beats) do
    case Tools.record_voice_over(directory, Enum.map(beats, & &1.text)) do
      {:ok, durations} ->
        durations

      {:error, :goth_disabled} ->
        nil

      {:error, reason} ->
        say(task, "The demo has no voice-over: the captions could not be spoken: #{inspect(reason)}")
        nil
    end
  end

  defp voiced(%Task{} = task, directory, video_times) do
    case Tools.mix_voice_over(directory, video_times) do
      {:ok, _video} -> :ok
      {:error, :no_ffmpeg} -> say(task, "The demo has no voice-over: ffmpeg is not installed on this machine.")
      {:error, {:encode_failed, output}} -> say(task, "The demo has no voice-over. ffmpeg said: #{tail(output)}")
    end
  end

  defp timed(beats, video_times) do
    ids = Enum.map(beats, &to_string(&1.id))

    Repo.update_all(
      from(b in DemoBeat,
        join: v in fragment("SELECT * FROM unnest(?::text[], ?::integer[]) AS v(id, video_ms)", ^ids, ^video_times),
        on: v.id == b.id,
        update: [set: [video_ms: v.video_ms]]
      ),
      []
    )
  end

  defp kept(%Task{id: task_id} = task, platform, video) do
    key = "tasks/#{task_id}/demo/#{platform}/demo.webm"

    with {:ok, bytes} <- File.read(video),
         :ok <- Storage.put_object(key, "video/webm", bytes) do
      Repo.insert!(%Demo{task_id: task_id, platform: platform, video: key},
        on_conflict: {:replace, [:video, :updated_at]},
        conflict_target: [:task_id, :platform]
      )

      published(task, platform, bytes)
    else
      {:error, reason} -> say(task, "The demo was encoded but could not be kept: #{inspect(reason)}")
    end
  end

  defp published(%Task{} = task, platform, video) do
    case Pipeline.read_demo(task, platform) do
      %Demo{} = demo -> publish(task, demo, platform, video)
      nil -> say(task, "The demo recorder did not save a write-up, so the demo was not published.")
    end
  end

  defp publish(%Task{issue: %Issue{} = issue} = task, %Demo{} = demo, platform, video) do
    %Project{} = project = Repo.get!(Project, task.project_id)

    name =
      if platform == :web, do: "#{issue.identifier}-demo.webm", else: "#{issue.identifier}-#{platform}-demo.webm"

    with {:ok, asset_url} <- Issues.upload_asset(%{issue | project: project}, name, "video/webm", video),
         {:ok, _comment} <- Issues.comment(Scope.for_system(), issue, %{body: comment(demo, asset_url, platform)}),
         :ok <- link_from_pull_request(project, task, asset_url, platform) do
      :ok
    else
      {:error, reason} -> say(task, "Could not publish the demo: #{inspect(reason)}")
    end
  end

  defp comment(%Demo{title: title, summary: summary}, asset_url, platform) do
    String.trim("## #{heading(platform)}: #{title}\n\n#{summary}") <> "\n\n[Watch the demo](#{asset_url})"
  end

  defp heading(:web), do: "Demo"
  defp heading(:ios), do: "iOS demo"
  defp heading(:android), do: "Android demo"

  defp link_from_pull_request(%Project{}, %Task{pr_number: nil}, _asset_url, _platform), do: :ok

  defp link_from_pull_request(%Project{} = project, %Task{pr_number: number}, asset_url, platform) do
    link = fn token ->
      with {:ok, %{"body" => body}} <- GitHub.get_pull_request(token, project.github_repo, number),
           do:
             GitHub.update_pull_request(token, project.github_repo, number, %{
               body: with_demo(body, asset_url, heading(platform))
             })
    end

    with {:ok, _updated} <- GitHub.with_installation_token(project.github_installation_id, link), do: :ok
  end

  defp with_demo(body, asset_url, heading) do
    section = "\n\n## #{heading}\n\n[Watch the demo](#{asset_url})"
    pattern = ~r/\n\n## #{heading}\n\n\[Watch the demo\]\([^)]*\)/

    if Regex.match?(pattern, body || ""),
      do: Regex.replace(pattern, body, section),
      else: String.trim_trailing(body || "") <> section
  end

  defp tail(output), do: String.slice(output, -500, 500)

  defp say(%Task{} = task, text) do
    {:ok, %Role{id: role_id}} = Roles.get_role(project_id: task.project_id, stage: :demo)

    case Repo.get_by(Run, task_id: task.id, role_id: role_id) do
      %Run{id: run_id} ->
        Pipeline.append_run_events(run_id, nil, ["[rail] " <> (text |> String.split() |> Enum.join(" "))])

      nil ->
        :ok
    end
  end
end
