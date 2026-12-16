defmodule Rail.Pipeline.Actions.ListTurnFilesTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DesignOption
  alias Rail.Pipeline.Schemas.FindingEvidence
  alias Rail.Pipeline.Schemas.TaskAttachment
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "List Turn Files"})

    {:ok, task} = Pipeline.create_task(issue, :review)
    %{task: task, bucket: stub_bucket()}
  end

  test "a task with nothing saved has no design, attachment or evidence files", %{task: task} do
    paths = Enum.map(Pipeline.list_turn_files(task), & &1.path)

    refute Enum.any?(paths, &(&1 =~ ~r{/(design|attachments|qa/evidence)/}))
  end

  test "the design's manifest is written from its options, and its pick once the human picked", %{task: task} do
    put_design(task, [
      %{key: "cards", title: "Cards", summary: "Tiles.", good_at: ["Scans"], costs: ["Space"], assumptions: "Ten."},
      %{key: "table", title: "Table"}
    ])

    manifest = Path.join([task.scratch_path, "design", "manifest.json"])
    picked = Path.join([task.scratch_path, "design", "picked"])
    files = Map.new(Pipeline.list_turn_files(task), &{&1.path, &1})

    assert %{data: data, mode: 0o644} = files[manifest]

    assert Jason.decode!(data) == %{
             "options" => [
               %{
                 "key" => "cards",
                 "title" => "Cards",
                 "summary" => "Tiles.",
                 "good_at" => ["Scans"],
                 "costs" => ["Space"],
                 "assumptions" => "Ten."
               },
               %{
                 "key" => "table",
                 "title" => "Table",
                 "summary" => "Table.",
                 "good_at" => [],
                 "costs" => [],
                 "assumptions" => ""
               }
             ]
           }

    refute Map.has_key?(files, picked)

    Repo.delete_all(DesignOption)
    put_design(task, [%{key: "table", title: "Table"}], picked: "table")
    files = Map.new(Pipeline.list_turn_files(task), &{&1.path, &1.data})

    assert files[picked] == "table"
    assert %{"options" => [%{"key" => "table"}]} = Jason.decode!(files[manifest])
  end

  test "each picture a person sent is written at its attachments path from the bucket, one the bucket lost left out",
       %{task: task, bucket: bucket} do
    [kept, lost] = for _n <- 1..2, do: "#{Ecto.UUID.generate()}.png"
    put_bucket_object(bucket, "tasks/#{task.id}/attachments/#{kept}", "image/png", "PNG")

    for name <- [kept, lost],
        do: Repo.insert!(%TaskAttachment{task_id: task.id, project_id: task.project_id, name: name})

    files =
      for %{path: path, data: data} <- Pipeline.read_turn_files(Pipeline.list_turn_files(task)),
          path =~ "/attachments/",
          do: {path, data}

    assert files == [{Path.join([task.scratch_path, "attachments", kept]), "PNG"}]
  end

  test "each file a finding attached is written at its QA path from the bucket, leaving out what is not in it", %{
    task: task,
    bucket: bucket
  } do
    qa = Path.join(task.scratch_path, "qa")
    stub(Tools, :get_sandbox_file, fn _task, _path -> {:ok, "log line"} end)

    {:ok, finding} =
      Pipeline.save_finding(task, %{
        "key" => "send-twice",
        "kind" => "screen",
        "raised_by" => "explorer",
        "title" => "Send stays enabled while a round is on its way",
        "problem" => "A second click sends the same comments twice.",
        "screen" => "Engineer tab, Diff toolbar",
        "steps" => ["Comment on 2 lines", "Click Send", "Click it again"],
        "check" => "send-once",
        "fix" => "Disable Send from the click until the server answers.",
        "why" => "Two runs for one round.",
        "rule" => "A round is sent once, however many times Send is pressed.",
        "severity" => "major",
        "recommendation" => "fix",
        "places" => [%{"screen" => "Engineer tab, Diff toolbar", "steps" => ["Click Send"]}],
        "evidence" => [%{"name" => "log", "kind" => "log", "path" => "server.log"}]
      })

    assert [%FindingEvidence{path: "evidence/send-twice/" <> _copy = copied} = attached] = finding.evidence
    big = "evidence/send-twice/2-big.log"
    lost = "evidence/send-twice/3-lost.log"
    put_bucket_object(bucket, "tasks/#{task.id}/#{big}", "text/plain", :binary.copy("x", 10 * 1_048_576 + 1))
    put_bucket_object(bucket, "tasks/#{task.id}/qa/shots/s.jpg", "image/jpeg", "JPEG")

    finding
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_embed(:evidence, [
      attached,
      %{attached | path: big},
      %{attached | path: lost},
      %{attached | path: "shots/s.jpg"},
      %{attached | path: nil, text: "said"}
    ])
    |> Repo.update!()

    files =
      for %{path: path, data: data} <- Pipeline.read_turn_files(Pipeline.list_turn_files(task)),
          String.starts_with?(path, qa <> "/"),
          do: {path, data}

    assert files == [{Path.join(qa, copied), "log line"}]
  end

  test "a task whose CI failed gets its whole output at the CI run's stream path", %{task: task} do
    {:ok, role} = Roles.get_role(project_id: task.project_id, stage: :engineer)

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :finished, started_at: DateTime.utc_now()})

    %OsProcess{id: ci_id, stream_path: stream_path} =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: task.id,
        kind: :ci,
        command: "mise run ci",
        exit_code: 1,
        stream_path: Path.join([task.scratch_path, "streams", "ci.log"]),
        status: :finished,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    _logged = Pipeline.append_run_events(run.id, ci_id, ["1 test, 1 failure"])

    assert %{data: "1 test, 1 failure", mode: 0o644} =
             Enum.find(Pipeline.read_turn_files(Pipeline.list_turn_files(task)), &(&1.path == stream_path))
  end

  test "a file on Rail's own disk never reaches a turn", %{task: task} do
    qa = Path.join(task.scratch_path, "qa")
    File.mkdir_p!(qa)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    File.write!(Path.join(qa, "left-behind.log"), "stale")

    refute Enum.any?(Pipeline.list_turn_files(task), &String.ends_with?(&1.path, "left-behind.log"))
  end
end
