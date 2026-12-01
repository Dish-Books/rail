defmodule Rail.Tools.Schemas.OsProcessTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools.Schemas.OsProcess

  test "describe_memory_top/1 names what was using the most, with what each ran under" do
    top = [
      %{"command" => "cc1plus", "rss_mb" => 1946, "under" => ["g++", "make", "kerl"]},
      %{"command" => "claude", "rss_mb" => 412, "under" => []}
    ]

    assert OsProcess.describe_memory_top(%OsProcess{memory_top: top}) ==
             "cc1plus 1.9 GB (under g++, make, kerl), claude 412 MB"

    assert OsProcess.describe_memory_top(%OsProcess{memory_top: []}) == nil
    assert OsProcess.describe_memory_top(%OsProcess{}) == nil
  end

  test "changeset/2 with valid attributes" do
    run_id = UXID.generate!(prefix: "run")
    task_id = UXID.generate!(prefix: "tsk")
    now = DateTime.utc_now()

    attrs = %{
      run_id: run_id,
      task_id: task_id,
      stream_path: "/tmp/rail/streams/test.ndjson",
      status: :running,
      started_at: now
    }

    changeset = OsProcess.changeset(%OsProcess{}, attrs)
    assert changeset.valid?

    assert get_change(changeset, :run_id) == run_id
    assert get_change(changeset, :task_id) == task_id
    refute get_field(changeset, :is_chat)
    assert get_change(changeset, :status) == :running
  end

  test "changeset/2 validates required fields" do
    changeset = OsProcess.changeset(%OsProcess{}, %{})
    refute changeset.valid?

    errors = errors_on(changeset)
    assert "can't be blank" in errors.run_id
    assert "can't be blank" in errors.task_id
    assert "can't be blank" in errors.stream_path
    assert "can't be blank" in errors.status
    assert "can't be blank" in errors.started_at
  end

  test "changeset/2 validates enum fields" do
    changeset =
      OsProcess.changeset(%OsProcess{}, %{
        run_id: UXID.generate!(prefix: "run"),
        task_id: UXID.generate!(prefix: "tsk"),
        stream_path: "/tmp/rail/streams/test.ndjson",
        status: "invalid_status",
        started_at: DateTime.utc_now()
      })

    refute changeset.valid?
    errors = errors_on(changeset)
    assert "is invalid" in errors.status
  end

  test "statuses/0 returns the expected list" do
    assert :starting in OsProcess.statuses()
    assert :running in OsProcess.statuses()
    assert :finished in OsProcess.statuses()
    assert :adopted_dead in OsProcess.statuses()
    assert :blocked_on_input in OsProcess.statuses()
  end

  test "insert and retrieve run" do
    run =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: UXID.generate!(prefix: "rol"),
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    {:ok, os_process} =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: "/tmp/rail/streams/#{run.id}.ndjson",
        status: :starting,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert()

    assert String.starts_with?(os_process.id, "proc_")
    assert os_process.run_id == run.id
    assert os_process.status == :starting
  end

  # A process nobody recorded a start for has run for no time anybody can
  # account for, which reads better than a negative number or a crash.
  test "a process with no start has no duration" do
    assert OsProcess.duration_seconds(%OsProcess{}, DateTime.utc_now()) == 0
  end

  test "a running process has run since it started, and one that ended until it last changed" do
    started = DateTime.shift(DateTime.utc_now(), minute: -10)
    now = DateTime.shift(started, minute: 10)
    running = %OsProcess{status: :running, started_at: started}
    ended = %OsProcess{status: :finished, started_at: started, updated_at: DateTime.shift(started, minute: 3)}

    assert OsProcess.duration_seconds(running, now) == 600
    assert OsProcess.duration_seconds(ended, now) == 180
    assert OsProcess.total_duration_seconds([running, ended], now) == 780
  end

  # A turn waiting in line has not started, so none of its wait counts as work.
  test "a process waiting for resources has no duration yet" do
    started = DateTime.shift(DateTime.utc_now(), minute: -10)
    assert OsProcess.duration_seconds(%OsProcess{status: :waiting_for_resources, started_at: started}) == 0
  end

  test "a platform check, like Plan's setup, runs beside its agent and says nothing about the run" do
    assert OsProcess.beside_agent?(%OsProcess{kind: :check})
    assert OsProcess.beside_agent?(%OsProcess{kind: :setup, run: %Run{role: %Role{stage: :plan}}})
    refute OsProcess.beside_agent?(%OsProcess{kind: :ci})
  end

  test "an agent's turn is no command; setup, CI and checks are" do
    refute OsProcess.command?(%OsProcess{kind: :agent})
    assert OsProcess.command?(%OsProcess{kind: :ci})
  end
end
