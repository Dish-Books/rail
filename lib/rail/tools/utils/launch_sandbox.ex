defmodule Rail.Tools.Utils.LaunchSandbox do
  @moduledoc false

  import Rail.Tools.Utils.Env
  import Rail.Tools.Utils.ScratchFiles
  import Rail.Tools.Utils.StartSandbox

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools.FollowerSupervisor
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Starts a waiting process from its launch spec in its task's pod, with `files` (`%{path: path, data: data, mode:
  mode}`) put there before it starts, making the pod if the task has none, marks it
  running and hands it to a Follower, which waits for the pod's runner and asks it to start the process. `os_process`
  must carry its run, preloaded down to its `role`, its `backend`, and its task down to its `project`.

  Its clock starts now, so time spent waiting never counts against a command's timeout. Returns `{:ok, os_process}`,
  or `{:error, reason}` with the row failed when nothing started.
  """
  def launch_sandbox(%OsProcess{} = os_process, files \\ []) do
    spec = OsProcess.launch_spec(os_process)

    case start(os_process, spec, files) do
      {:ok, attrs} ->
        now = DateTime.utc_now()
        deadline_at = if is_integer(spec["timeout_ms"]), do: DateTime.add(now, spec["timeout_ms"], :millisecond)

        os_process
        |> OsProcess.changeset(
          Map.merge(%{status: :running, started_at: now, deadline_at: deadline_at, launch: nil}, attrs)
        )
        |> Repo.update!()
        |> follow()

      {:error, reason} ->
        os_process
        |> OsProcess.changeset(%{
          status: :failed,
          ended_reason: :failed_to_start,
          ended_at: DateTime.utc_now(),
          exit_code: -1,
          launch: nil
        })
        |> Repo.update!()

        {:error, reason}
    end
  end

  # The command goes to its task's sandbox, whose runner starts it from `launch` once its Follower asks: the row keeps
  # that until the runner says it started.
  defp start(%OsProcess{task: %Task{project: %Project{} = project}} = os_process, spec, files) do
    with {:ok, sandbox} <- start_sandbox(os_process) do
      exec = %{
        "argv" => [spec["executable"] | spec["args"]],
        "env" =>
          spec["env"]
          |> Map.merge(Project.platform_settings(project, os_process.platform).env)
          |> claude_env(os_process)
          |> env()
          |> schedulers(os_process),
        "cwd" => spec["cwd"],
        "files" => claude_files(os_process, spec) ++ turn_files(os_process, spec) ++ Enum.map(files, &encode_file/1),
        "claude" => os_process.kind == :agent,
        "stdin" => spec["stdin_path"] && Base.encode64(File.read!(spec["stdin_path"])),
        "stderr" => if(spec["stdout_path"] == spec["stderr_path"], do: "merge", else: "separate")
      }

      {:ok, %{sandbox_id: sandbox.id, launch: Jason.encode!(exec)}}
    end
  end

  # An agent's Claude keeps no login: the runner points it at Rail's proxy, and it sends nothing past it.
  defp claude_env(env, %OsProcess{kind: :agent}) do
    Map.merge(env, %{
      "CLAUDE_CONFIG_DIR" => Backend.sandbox_config_dir(),
      "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC" => "1"
    })
  end

  defp claude_env(env, %OsProcess{}), do: env

  # The checkout is trusted, as accepting Claude Code's dialog there would, and a conversation the turn resumes is put
  # back where the CLI looks for it: a new container has neither.
  defp claude_files(%OsProcess{kind: :agent, backend: %Backend{} = backend}, %{"cwd" => cwd, "args" => args}) do
    trust = %{"projects" => %{cwd => %{"hasTrustDialogAccepted" => true}}}

    config = %{
      "path" => Path.join(Backend.sandbox_config_dir(), ".claude.json"),
      "data" => encode(trust),
      "mode" => 0o600
    }

    transcript =
      with {_before, ["--resume", conversation_id | _rest]} <- Enum.split_while(args, &(&1 != "--resume")),
           name = "#{conversation_id}.jsonl",
           {:ok, data} <- File.read(Path.join(Backend.session_dir(backend, cwd), name)) do
        [%{"path" => Path.join(Backend.sandbox_session_dir(cwd), name), "data" => Base.encode64(data), "mode" => 0o600}]
      else
        _none -> []
      end

    [config | transcript]
  end

  defp claude_files(%OsProcess{}, _spec), do: []

  # An agent turn finds what Rail wrote for it in the scratch folder, as it did when that folder was shared.
  defp turn_files(%OsProcess{kind: :agent, task: task} = os_process, %{"args" => args}),
    do: scratch_files(task, args) ++ kit_files(os_process)

  defp turn_files(%OsProcess{}, _spec), do: []

  # A pod reaches nothing of Rail's port, so a design page loads Rail's kit from a copy in the scratch folder.
  defp kit_files(%OsProcess{run: %Run{role: %Role{stage: stage}}, task: %Task{scratch_path: scratch}})
       when stage in [:plan, :review_lead] do
    for path <- Path.wildcard(Path.join(Rail.design_kit_dir(), "*")), File.regular?(path) do
      target = Path.join([scratch, "design-kit", Path.basename(path)])
      %{"path" => target, "data" => Base.encode64(File.read!(path)), "mode" => 0o644}
    end
  end

  defp kit_files(%OsProcess{}), do: []

  defp encode(map), do: map |> Jason.encode!() |> Base.encode64()

  defp encode_file(%{path: path, data: data, mode: mode}),
    do: %{"path" => path, "data" => Base.encode64(data), "mode" => mode}

  # The BEAM sizes itself to the ceiling, and ExUnit runs twice as many cases as
  # it has schedulers, so a CI suite on a busy machine would pile far more work on
  # its share than its reservation. Pinning CI's schedulers to the reservation
  # keeps its tests in proportion; a flag the project set itself comes after, and
  # wins. An agent's turn keeps the whole ceiling for its compiles.
  defp schedulers(env, %OsProcess{kind: :ci, reserved_cpus: cpus}) do
    Map.put(env, "ERL_FLAGS", String.trim("+S #{cpus}:#{cpus} #{env["ERL_FLAGS"]}"))
  end

  defp schedulers(env, %OsProcess{}), do: env

  defp follow(%OsProcess{} = os_process) do
    with {:ok, _follower_pid} <- FollowerSupervisor.start_follower(os_process) do
      {:ok, os_process}
    end
  end
end
