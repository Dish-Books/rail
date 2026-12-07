defmodule Rail.Tools.Utils.PlaceOnAccount do
  @moduledoc false

  import Rail.Tools.Utils.BackendEnv
  import Rail.Tools.Utils.EnqueueSandbox
  import Rail.Tools.Utils.EnsureExecutable
  import Rail.Tools.Utils.PickBackend

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Workers.StartAfterUsageReset

  @doc """
  Puts an agent turn on the account standing highest and hands it to the sandbox
  line. A resumed conversation goes wherever there is room, since its transcript
  is on its task's own disk.

  The pick and the stamp are one step on this machine, so turns started together
  see each other and split across accounts. When every account it could go to is
  used up, the row waits for usage instead, holding no reservation and keeping
  `argv` and `token` until a job at the earliest reset places it again. A turn
  that can only go to a signed-out account joins the line on it, and the line
  holds it until that account is signed in. `run` carries its task, down to the
  project, and its role.

  Returns what `enqueue_sandbox/4` does, `{:waiting_for_usage, os_process,
  resets_at}`, or `{:error, reason}` with the row failed to start.
  """
  def place_on_account(%OsProcess{} = os_process, %Run{task: %Task{} = task, role: %Role{} = role} = run, argv, token) do
    placed =
      :global.trans({:rail_account_placement, self()}, fn ->
        case pick_backend(role.cli, role.model) do
          {placed, backend} when placed in [:ok, :held] ->
            {:ok, backend, os_process |> OsProcess.changeset(%{backend_id: backend.id}) |> Repo.update!()}

          wait_or_refusal ->
            wait_or_refusal
        end
      end)

    case placed do
      {:ok, backend, stamped} ->
        with :ok <- ensure_executable(backend.executable_path, stamped, run) do
          spec = launch_spec(backend, argv, stamped.stream_path, task, token)
          enqueue_sandbox(stamped, run, spec, %{cpus: role.reserved_cpus, memory_gb: role.reserved_memory_gb})
        end

      {:wait, resets_at} ->
        park(os_process, run, %{"argv" => argv, "token" => token}, resets_at)

      {:error, :no_account} ->
        refuse(os_process, Backend.no_account_error(role.model, role.name))
    end
  end

  defp park(%OsProcess{} = os_process, %Run{} = run, kept, resets_at) do
    parked =
      os_process
      |> OsProcess.changeset(%{
        status: :waiting_for_usage,
        queued_at: DateTime.utc_now(),
        backend_id: nil,
        launch: Jason.encode!(kept)
      })
      |> Repo.update!()

    {:ok, _waiting} = Pipeline.update_run(run, %{status: :waiting_for_usage})

    at = Calendar.strftime(resets_at, "%-I:%M %p UTC on %b %-d")

    line =
      "[rail] Every signed-in account offering #{run.role.model} has used up its usage, so this turn waits. " <>
        "It starts on its own when the earliest resets, at #{at}."

    Pipeline.append_run_events(run.id, parked.id, [line])
    {:ok, _job} = %{os_process_id: parked.id} |> StartAfterUsageReset.new(scheduled_at: resets_at) |> Oban.insert()
    Phoenix.PubSub.broadcast(Rail.PubSub, "run:#{run.id}", {:run_changed, run.id})

    {:waiting_for_usage, parked, resets_at}
  end

  defp refuse(%OsProcess{} = os_process, error) do
    os_process
    |> OsProcess.changeset(%{
      status: :failed,
      ended_reason: :failed_to_start,
      ended_at: DateTime.utc_now(),
      exit_code: -1,
      launch: nil
    })
    |> Repo.update!()

    {:error, error}
  end

  defp launch_spec(backend, argv, stream_path, %Task{} = task, token) do
    {args, stdin} =
      case argv do
        ["-p", prompt | rest] when is_binary(prompt) -> {["-p" | rest], prompt}
        _no_prompt -> {argv, nil}
      end

    {args, system_prompt} =
      case Enum.split_while(args, &(&1 != "--append-system-prompt")) do
        {before, ["--append-system-prompt", system_prompt | rest]} ->
          {before ++ ["--append-system-prompt-file", "#{stream_path}.system-prompt" | rest], system_prompt}

        {_all, []} ->
          {args, nil}
      end

    %{
      "executable" => Backend.command(backend),
      "args" => args,
      "env" => backend |> backend_env() |> Map.put("RAIL_MCP_TOKEN", token),
      "cwd" => task.checkout_path,
      "stdout_path" => stream_path,
      "stderr_path" => "#{stream_path}.err",
      "stdin" => stdin,
      "system_prompt" => system_prompt
    }
  end
end
