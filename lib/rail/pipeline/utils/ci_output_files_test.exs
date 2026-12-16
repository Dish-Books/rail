defmodule Rail.Pipeline.Utils.CiOutputFilesTest do
  use Rail.DataCase, async: true

  import Rail.Pipeline.Utils.CiOutputFiles

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Roles
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "CI Output Files"})

    {:ok, task} = Pipeline.create_task(issue, :plan)
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :finished, started_at: DateTime.utc_now()})

    ci = fn platform, attrs, lines ->
      os_process =
        %OsProcess{}
        |> OsProcess.changeset(
          Map.merge(
            %{
              run_id: run.id,
              task_id: task.id,
              kind: :ci,
              platform: platform,
              command: "#{platform} ci",
              stream_path: Path.join([task.scratch_path, "streams", "#{Ecto.UUID.generate()}.log"]),
              status: :finished,
              started_at: DateTime.utc_now()
            },
            attrs
          )
        )
        |> Repo.insert!()

      _logged = Pipeline.append_run_events(run.id, os_process.id, lines)
      os_process
    end

    %{task: task, ci: ci}
  end

  test "each platform whose newest CI failed gets its output as plain text at its stream path, and no other", %{
    task: task,
    ci: ci
  } do
    %OsProcess{stream_path: web_path} = ci.(:web, %{exit_code: 1}, ["\e[31m1 test, 1 failure\e[0m", "web lane done"])
    ci.(:ios, %{exit_code: 1}, ["ios broke"])
    ci.(:ios, %{exit_code: 0}, ["ios passed"])
    ci.(:android, %{exit_code: -1, ended_reason: :finished}, ["android half way"])
    ci.(:android, %{status: :running, exit_code: nil}, ["android still going"])

    assert [%{path: ^web_path, data: "1 test, 1 failure\nweb lane done", mode: 0o644}] =
             Pipeline.read_turn_files(ci_output_files(task))
  end

  test "an output over 4 MB keeps its last 4 MB", %{task: task, ci: ci} do
    lines = Enum.concat(List.duplicate(String.duplicate("x", 1_023), 4_200), ["the last line"])
    ci.(:web, %{exit_code: 2}, lines)

    assert [%{data: data}] = Pipeline.read_turn_files(ci_output_files(task))
    assert byte_size(data) == 4 * 1_048_576
    assert String.ends_with?(data, "x\nthe last line")
  end
end
