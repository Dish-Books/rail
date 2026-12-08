defmodule Rail.Pipeline.Workers.EncodeDemoTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  import Ecto.Query

  alias Rail.Git
  alias Rail.GitHub.Client
  alias Rail.Issues
  alias Rail.Issues.Schemas.Comment
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.DemoBeat
  alias Rail.Pipeline.Workers.EncodeDemo
  alias Rail.Roles
  alias Rail.Storage.Clients.ObjectStorage
  alias Rail.Tools

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :demo)

    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Encode Demo"})

    {:ok, task} = Pipeline.create_task(issue, :review)
    demo_dir = Path.join(task.scratch_path, "demo")
    File.mkdir_p!(demo_dir)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :running,
        conversation_id: "sess_encode_demo",
        started_at: DateTime.utc_now()
      })

    %{task: task, run: run, demo_dir: demo_dir}
  end

  test "each caption learns where it plays in the video, and keeps where it was said", %{
    task: task,
    demo_dir: demo_dir
  } do
    File.mkdir_p!(Path.join(demo_dir, "frames"))
    File.write!(Path.join(demo_dir, "demo.webm"), "webm bytes")
    {:ok, _beat} = Pipeline.save_demo_beat(task, :web, %{recorded_ms: 0, text: "Starting on the bills page"})

    {:ok, _beat} =
      Pipeline.save_demo_beat(task, :web, %{
        recorded_ms: 95_000,
        text: "Saved exactly as entered",
        criterion: "A bill saves"
      })

    {:ok, _demo} = Pipeline.save_demo_cut(task, :web, 40_000)

    expect(Tools, :encode_recording, fn ^demo_dir, [{0, 1_250}, {95_000, 1_200}], :reading, [40_000] ->
      {:ok, Path.join(demo_dir, "demo.webm"), [0, 31_000]}
    end)

    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})

    assert [
             %DemoBeat{at_ms: 0, recorded_ms: 0, text: "Starting on the bills page"},
             %DemoBeat{at_ms: 31_000, recorded_ms: 95_000, criterion: "A bill saves"}
           ] = Pipeline.list_demo_beats(task)
  end

  test "each caption is spoken, timed by its line, and plays where its line starts with the voice mixed in there", %{
    task: task,
    run: run,
    demo_dir: demo_dir
  } do
    File.mkdir_p!(Path.join(demo_dir, "frames"))
    File.write!(Path.join(demo_dir, "demo.webm"), "webm bytes")
    {:ok, _beat} = Pipeline.save_demo_beat(task, :web, %{recorded_ms: 0, text: "Starting on the bills page"})
    {:ok, _beat} = Pipeline.save_demo_beat(task, :web, %{recorded_ms: 95_000, text: "Saved exactly as entered"})
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

    expect(Tools, :record_voice_over, fn ^demo_dir, ["Starting on the bills page", "Saved exactly as entered"] ->
      {:ok, [2_000, 500]}
    end)

    expect(Tools, :encode_recording, fn ^demo_dir, [{0, 2_000}, {95_000, 500}], :spoken, [] ->
      {:ok, Path.join(demo_dir, "demo.webm"), [300, 3_300]}
    end)

    expect(Tools, :mix_voice_over, fn ^demo_dir, [300, 3_300] -> {:ok, Path.join(demo_dir, "demo.webm")} end)

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})
    refute Enum.any?(Pipeline.list_run_events(run), &(&1.line =~ "voice-over"))

    assert [%DemoBeat{at_ms: 300, recorded_ms: 0}, %DemoBeat{at_ms: 3_300, recorded_ms: 95_000}] =
             Pipeline.list_demo_beats(task)
  end

  test "a voice that could not be spoken or mixed is said, and the demo goes out silent", %{
    task: task,
    run: run,
    demo_dir: demo_dir
  } do
    File.mkdir_p!(Path.join(demo_dir, "frames"))
    File.write!(Path.join(demo_dir, "demo.webm"), "webm bytes")
    {:ok, _beat} = Pipeline.save_demo_beat(task, :web, %{recorded_ms: 0, text: "Starting here"})
    Req.Test.expect(ObjectStorage, 3, &Plug.Conn.send_resp(&1, 200, ""))

    expect(Tools, :record_voice_over, fn ^demo_dir, ["Starting here"] -> {:error, {:speech_error, 429, "slow"}} end)

    expect(Tools, :encode_recording, fn ^demo_dir, [{0, 1_200}], :reading, [] ->
      {:ok, Path.join(demo_dir, "demo.webm"), [0]}
    end)

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})

    assert [%{line: "[rail] The demo has no voice-over: the captions could not be spoken: " <> _reason} | _rest] =
             Pipeline.list_run_events(run)

    expect(Tools, :record_voice_over, fn ^demo_dir, _lines -> {:ok, [300]} end)

    expect(Tools, :encode_recording, fn ^demo_dir, _marks, :spoken, [] -> {:ok, Path.join(demo_dir, "demo.webm"), [0]} end)

    expect(Tools, :mix_voice_over, fn ^demo_dir, [0] -> {:error, {:encode_failed, "Unknown encoder\nlibopus"}} end)
    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})

    expect(Tools, :record_voice_over, fn ^demo_dir, _lines -> {:ok, [300]} end)

    expect(Tools, :encode_recording, fn ^demo_dir, _marks, :spoken, [] -> {:ok, Path.join(demo_dir, "demo.webm"), [0]} end)

    expect(Tools, :mix_voice_over, fn ^demo_dir, [0] -> {:error, :no_ffmpeg} end)
    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})

    lines = Enum.map(Pipeline.list_run_events(run), & &1.line)
    assert "[rail] The demo has no voice-over. ffmpeg said: Unknown encoder libopus" in lines
    assert "[rail] The demo has no voice-over: ffmpeg is not installed on this machine." in lines
  end

  @tag :real_issue_numbers
  test "a recorded demo is posted on the ticket and linked from the pull request at the issue's address on Rail", %{
    task: %{issue_id: issue_id} = task,
    run: run,
    demo_dir: demo_dir
  } do
    {:ok, task} = Pipeline.update_task(task, %{pr_number: 7, pr_is_draft: true})
    File.mkdir_p!(Path.join(demo_dir, "frames"))
    {:ok, _demo} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters."})
    File.write!(Path.join(demo_dir, "demo.webm"), "webm bytes")

    expect(Tools, :encode_recording, fn ^demo_dir, [], :reading, [] -> {:ok, Path.join(demo_dir, "demo.webm"), []} end)
    kept = "/rail_bucket/tasks/#{task.id}/demo/web/demo.webm"

    Req.Test.expect(ObjectStorage, fn %{method: "PUT", request_path: ^kept} = conn ->
      assert {:ok, "webm bytes", conn} = Plug.Conn.read_body(conn)
      Plug.Conn.send_resp(conn, 200, "")
    end)

    Req.Test.expect(ObjectStorage, fn conn ->
      assert %Plug.Conn{method: "PUT", request_path: "/rail_bucket/" <> key} = conn
      assert ["video/webm"] = Plug.Conn.get_req_header(conn, "content-type")
      assert {:ok, "webm bytes", conn} = Plug.Conn.read_body(conn)
      send(self(), {:stored, key})
      Plug.Conn.send_resp(conn, 200, "")
    end)

    Req.Test.expect(Client, 3, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/app/installations/" <> _id} ->
          Req.Test.json(conn, %{"token" => "ghs_token"})

        {"GET", "/repos/example/test-seed/pulls/7"} ->
          Req.Test.json(conn, %{"number" => 7, "body" => "Opened by Rail.\n\n## Demo\n\n[Watch the demo](old)"})

        {"PATCH", "/repos/example/test-seed/pulls/7"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(self(), {:pull_request, Jason.decode!(body)["body"]})
          Req.Test.json(conn, %{"number" => 7})
      end
    end)

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})
    assert [] = Pipeline.list_run_events(run)
    assert_received {:stored, key}
    assert [^issue_id, name] = String.split(key, "/")
    assert name =~ ~r/\A[0-9a-f-]{36}-TST-1-demo\.webm\z/
    url = "#{RailWeb.Endpoint.url()}/issues/#{issue_id}/assets/#{name}"

    comment = "## Demo: Filters\n\nIt filters.\n\n[Watch the demo](#{url})"
    assert [%Comment{body: ^comment}] = Repo.all(from c in Comment, where: c.issue_id == ^issue_id)
    assert_received {:pull_request, pull_request}
    assert pull_request == "Opened by Rail.\n\n## Demo\n\n[Watch the demo](#{url})"
    assert %Demo{video: "tasks/" <> _key} = Pipeline.read_demo(task)
  end

  @tag :real_issue_numbers
  test "an iOS demo is encoded from its folder and linked beside web's on the pull request", %{
    task: %{issue_id: issue_id} = task,
    run: run,
    demo_dir: demo_dir
  } do
    {:ok, task} = Pipeline.update_task(task, %{pr_number: 7})
    ios_dir = Path.join(demo_dir, "ios")
    File.mkdir_p!(Path.join(ios_dir, "frames"))
    {:ok, _demo} = Pipeline.start_demo_take(task, :ios, DateTime.utc_now())
    Repo.update_all(Demo, set: [title: "Bills", summary: "On the phone."])
    File.write!(Path.join(ios_dir, "demo.webm"), "ios webm")
    {:ok, _beat} = Pipeline.save_demo_beat(task, :ios, %{recorded_ms: 0, text: "Here"})

    expect(Tools, :record_voice_over, fn ^ios_dir, ["Here"] -> {:error, :goth_disabled} end)

    expect(Tools, :encode_recording, fn ^ios_dir, [_mark], :reading, [] -> {:ok, Path.join(ios_dir, "demo.webm"), [0]} end)

    kept = "/rail_bucket/tasks/#{task.id}/demo/ios/demo.webm"
    Req.Test.expect(ObjectStorage, fn %{request_path: ^kept} = conn -> Plug.Conn.send_resp(conn, 200, "") end)

    Req.Test.expect(ObjectStorage, fn conn ->
      assert {:ok, "ios webm", conn} = Plug.Conn.read_body(conn)
      send(self(), {:stored, conn.request_path})
      Plug.Conn.send_resp(conn, 200, "")
    end)

    Req.Test.expect(Client, 3, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/app/installations/" <> _id} ->
          Req.Test.json(conn, %{"token" => "ghs_token"})

        {"GET", _pull} ->
          Req.Test.json(conn, %{"number" => 7, "body" => "Opened by Rail.\n\n## Demo\n\n[Watch the demo](web)"})

        {"PATCH", _pull} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(self(), {:pull_request, Jason.decode!(body)["body"]})
          Req.Test.json(conn, %{"number" => 7})
      end
    end)

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id, platform: "ios"})
    assert [] = Pipeline.list_run_events(run)
    assert_received {:stored, path}
    assert path =~ ~r/-TST-1-ios-demo\.webm\z/

    assert [%Comment{body: "## iOS demo: Bills\n\nOn the phone.\n\n[Watch the demo](" <> _url}] =
             Repo.all(from c in Comment, where: c.issue_id == ^issue_id)

    assert_received {:pull_request,
                     "Opened by Rail.\n\n## Demo\n\n[Watch the demo](web)\n\n## iOS demo\n\n[Watch the demo](" <> _url}

    assert [%DemoBeat{video_ms: 0}] = Pipeline.list_demo_beats(task, :ios)
    assert %Demo{video: "tasks/" <> _key} = Pipeline.get_demo(task, :ios)
  end

  test "an Android demo goes on the ticket under its own heading", %{task: task, demo_dir: demo_dir} do
    android_dir = Path.join(demo_dir, "android")
    File.mkdir_p!(Path.join(android_dir, "frames"))
    Repo.insert!(%Demo{task_id: task.id, platform: :android, title: "Bills", summary: "On Android."})
    File.write!(Path.join(android_dir, "demo.webm"), "android webm")

    expect(Tools, :encode_recording, fn ^android_dir, [], :reading, [] ->
      {:ok, Path.join(android_dir, "demo.webm"), []}
    end)

    Req.Test.expect(ObjectStorage, 2, &Plug.Conn.send_resp(&1, 200, ""))

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id, platform: "android"})

    assert [%Comment{body: "## Android demo: Bills" <> _rest}] =
             Repo.all(from c in Comment, where: c.issue_id == ^task.issue_id)
  end

  test "a recorded demo on a task with no pull request goes on the ticket alone", %{
    task: task,
    run: run,
    demo_dir: demo_dir
  } do
    File.mkdir_p!(Path.join(demo_dir, "frames"))
    {:ok, _demo} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters."})
    File.write!(Path.join(demo_dir, "demo.webm"), "webm bytes")

    expect(Tools, :encode_recording, fn ^demo_dir, [], :reading, [] -> {:ok, Path.join(demo_dir, "demo.webm"), []} end)

    Req.Test.expect(ObjectStorage, 2, &Plug.Conn.send_resp(&1, 200, ""))

    Req.Test.stub(Client, fn _conn -> flunk("asked GitHub about a pull request the task does not have") end)

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})
    assert [] = Pipeline.list_run_events(run)

    assert [%Comment{body: "## Demo: Filters\n\nIt filters.\n\n[Watch the demo](" <> _url}] =
             Repo.all(from c in Comment, where: c.issue_id == ^task.issue_id)
  end

  test "a demo that could not be published says so on the demo recorder's run", %{
    task: task,
    run: run,
    demo_dir: demo_dir
  } do
    File.mkdir_p!(Path.join(demo_dir, "frames"))
    {:ok, _demo} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters."})
    File.write!(Path.join(demo_dir, "demo.webm"), "webm bytes")

    expect(Tools, :encode_recording, fn ^demo_dir, [], :reading, [] -> {:ok, Path.join(demo_dir, "demo.webm"), []} end)
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 500, "down"))

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})
    assert [%{line: "[rail] Could not publish the demo: " <> _reason}] = Pipeline.list_run_events(run)
  end

  test "a video the bucket would not keep is said, and neither shown nor published", %{
    task: task,
    run: run,
    demo_dir: demo_dir
  } do
    File.mkdir_p!(Path.join(demo_dir, "frames"))
    {:ok, _demo} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters."})
    File.write!(Path.join(demo_dir, "demo.webm"), "webm bytes")

    expect(Tools, :encode_recording, fn ^demo_dir, [], :reading, [] -> {:ok, Path.join(demo_dir, "demo.webm"), []} end)
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 503, "down"))

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})

    assert [%{line: "[rail] The demo was encoded but could not be kept: {:storage_error, 503, \"down\"}"}] =
             Pipeline.list_run_events(run)

    assert %Demo{video: nil} = Pipeline.read_demo(task)
    assert [] = Repo.all(from c in Comment, where: c.issue_id == ^task.issue_id)
  end

  test "a take never started, or one a deploy wiped, says to record it again", %{task: task, run: run} do
    reject(&Tools.encode_recording/4)

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})

    assert [
             %{
               line:
                 "[rail] Nothing was recorded: the demo recorder never called demo_start, or Rail restarted during " <>
                   "the take and its frames went with it. Record the demo again."
             }
           ] = Pipeline.list_run_events(run)
  end

  test "a browser that painted nothing is not a video", %{task: task, run: run, demo_dir: demo_dir} do
    File.mkdir_p!(Path.join(demo_dir, "frames"))

    expect(Tools, :encode_recording, fn ^demo_dir, [], :reading, [] -> {:error, :nothing_recorded} end)

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})

    assert [%{line: "[rail] The browser painted no frames, so there is no demo to watch."}] =
             Pipeline.list_run_events(run)
  end

  test "a machine with no ffmpeg says that rather than blaming the recording", %{
    task: task,
    run: run,
    demo_dir: demo_dir
  } do
    File.mkdir_p!(Path.join(demo_dir, "frames"))

    expect(Tools, :encode_recording, fn ^demo_dir, [], :reading, [] -> {:error, :no_ffmpeg} end)

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})

    assert [%{line: "[rail] The demo could not be encoded: ffmpeg is not installed on this machine."}] =
             Pipeline.list_run_events(run)
  end

  test "an encode that failed says what ffmpeg said, on one line", %{task: task, run: run, demo_dir: demo_dir} do
    File.mkdir_p!(Path.join(demo_dir, "frames"))

    expect(Tools, :encode_recording, fn ^demo_dir, [], :reading, [] ->
      {:error, {:encode_failed, "frames/000000.jpg:\nInvalid data"}}
    end)

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})

    assert [%{line: "[rail] The demo could not be encoded. ffmpeg said: frames/000000.jpg: Invalid data"}] =
             Pipeline.list_run_events(run)
  end

  test "a take with no write-up is encoded and kept, and not published", %{task: task, run: run, demo_dir: demo_dir} do
    File.mkdir_p!(Path.join(demo_dir, "frames"))
    File.write!(Path.join(demo_dir, "demo.webm"), "webm bytes")

    expect(Tools, :encode_recording, fn ^demo_dir, [], :reading, [] -> {:ok, Path.join(demo_dir, "demo.webm"), []} end)
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})

    assert [%{line: "[rail] The demo recorder did not save a write-up, so the demo was not published."}] =
             Pipeline.list_run_events(run)

    assert %Demo{video: "tasks/" <> _key, summary: nil} = Pipeline.get_demo(task)
  end

  test "an encoded video a deploy wiped before it was kept is said", %{task: task, run: run, demo_dir: demo_dir} do
    File.mkdir_p!(Path.join(demo_dir, "frames"))

    expect(Tools, :encode_recording, fn ^demo_dir, [], :reading, [] -> {:ok, Path.join(demo_dir, "demo.webm"), []} end)

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})
    assert [%{line: "[rail] The demo was encoded but could not be kept: :enoent"}] = Pipeline.list_run_events(run)
  end

  test "whatever came of it, the task's outputs are told to read again", %{task: %{id: task_id}} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")

    assert :ok = perform_job(EncodeDemo, %{task_id: task_id})
    assert_received {:output_saved, ^task_id}
  end

  test "a task with no demo recorder run has nowhere to say what went wrong", %{task: task, run: run} do
    Repo.delete!(run)

    assert :ok = perform_job(EncodeDemo, %{task_id: task.id})
  end

  test "an encode cut off once is tried a second time", %{task: %{id: task_id}} do
    assert %{max_attempts: 2} = EncodeDemo.new(%{task_id: task_id}).changes
  end

  test "a task gone before its encode ran has nothing to encode" do
    reject(&Tools.encode_recording/4)

    assert :ok = perform_job(EncodeDemo, %{task_id: "tsk_gone"})
  end
end
