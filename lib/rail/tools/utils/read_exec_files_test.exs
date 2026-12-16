defmodule Rail.Tools.Utils.ReadExecFilesTest do
  use Rail.DataCase, async: true

  import Rail.Tools.Utils.ReadExecFiles

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Roles
  alias Rail.Tools.Schemas.OsProcess

  test "each file an exec names is read from where it is kept, in order, and one whose bytes are gone or too big is left out" do
    kit = Path.join(System.tmp_dir!(), "kit_#{System.unique_integer([:positive])}")
    File.mkdir_p!(kit)
    on_exit(fn -> File.rm_rf(kit) end)
    File.write!(Path.join(kit, "tailwind.js"), "tw")
    stub(Rail, :design_kit_dir, fn -> kit end)

    bucket = stub_bucket()
    put_bucket_object(bucket, "tasks/t/shot.jpg", "image/jpeg", "JPEG")
    put_bucket_object(bucket, "tasks/t/big.mov", "video/quicktime", "too long")

    files = [
      %{"path" => "/s/prompt.md", "data" => Base.encode64("Be brief."), "mode" => 0o644},
      %{"path" => "/s/design-kit/tailwind.js", "kit" => "tailwind.js", "mode" => 0o644},
      %{"path" => "/s/design-kit/retired.js", "kit" => "../retired.js", "mode" => 0o644},
      %{"path" => "/s/qa/shot.jpg", "object" => "tasks/t/shot.jpg", "mode" => 0o644},
      %{"path" => "/s/qa/lost.jpg", "object" => "tasks/t/lost.jpg", "mode" => 0o644},
      %{"path" => "/s/ticket-files/big.mov", "object" => "tasks/t/big.mov", "max_bytes" => 4, "mode" => 0o644},
      %{"path" => "/s/streams/ci.log", "ci_output" => "proc_gone", "mode" => 0o644}
    ]

    read = [
      %{"path" => "/s/prompt.md", "bytes" => "Be brief.", "mode" => 0o644},
      %{"path" => "/s/design-kit/tailwind.js", "bytes" => "tw", "mode" => 0o644},
      %{"path" => "/s/qa/shot.jpg", "bytes" => "JPEG", "mode" => 0o644}
    ]

    assert %{"argv" => ["claude"], "files" => ^read} = read_exec_files(%{"argv" => ["claude"], "files" => files})
  end

  test "a CI run's output is read from its events when the exec is sent", %{project: project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "CI"})
    {:ok, task} = Pipeline.create_task(issue, :review)
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :finished, started_at: DateTime.utc_now()})

    %OsProcess{id: id} =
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

    _logged = Pipeline.append_run_events(run.id, id, ["\e[31m1 test, 1 failure\e[0m"])
    exec = %{"files" => [%{"path" => "/s/streams/ci.log", "ci_output" => id, "mode" => 0o644}]}

    assert %{"files" => [%{"bytes" => "1 test, 1 failure"}]} = read_exec_files(exec)
  end

  test "an exec with no files, or none at all, is left as it is" do
    assert read_exec_files(%{"argv" => ["true"]}) == %{"argv" => ["true"]}
    assert read_exec_files(nil) == nil
  end
end
