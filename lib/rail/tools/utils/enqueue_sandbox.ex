defmodule Rail.Tools.Utils.EnqueueSandbox do
  @moduledoc false

  import Rail.Tools.Utils.AdmitSandboxes

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Repo
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Starts `os_process` from the launch `spec` in its task's pod, which asks the cluster for `requests`
  (`%{cpus: cpus, memory_gb: gb}`) when this process is the one that starts it.

  Returns `{:ok, os_process}` once it is handed to its pod, `{:waiting, os_process}` with its run marked waiting and a
  line in its log saying why (an agent turn on a signed-out account), or `{:error, reason}` when it could not be
  started.
  """
  def enqueue_sandbox(%OsProcess{} = os_process, %Run{} = run, spec, %{cpus: cpus, memory_gb: memory_gb})
      when is_map(spec) do
    queued =
      os_process
      |> OsProcess.changeset(%{
        status: :waiting_for_resources,
        reserved_cpus: cpus,
        reserved_memory_gb: memory_gb,
        queued_at: DateTime.utc_now(),
        launch: Jason.encode!(spec)
      })
      |> Repo.update!()

    results = admit_sandboxes(own: queued.id)
    current = OsProcess |> Repo.get!(queued.id) |> Repo.preload(:backend)

    cond do
      Map.has_key?(results, queued.id) -> results[queued.id]
      current.status == :waiting_for_resources -> {:waiting, announce(current, run)}
      # coveralls-ignore-next-line (another pass started it between the two, which no test can time)
      true -> {:ok, current}
    end
  end

  defp announce(%OsProcess{kind: kind, platform: platform} = os_process, %Run{} = run)
       when kind != :agent and platform in [:ios, :android] do
    line =
      "[rail] It waits for a Mac with the #{if platform == :ios, do: "iOS Simulator", else: "Android emulator"}, " <>
        "which another task is using. It starts on its own once one is free."

    Pipeline.append_run_events(run.id, os_process.id, [line])
    Phoenix.PubSub.broadcast(Rail.PubSub, "run:#{run.id}", {:run_changed, run.id})
    os_process
  end

  defp announce(%OsProcess{kind: :agent, backend: %Backend{} = backend} = os_process, %Run{} = run) do
    line =
      "[rail] This turn is held, because the #{backend.label || backend.name} backend is signed out. " <>
        "It starts on its own once someone signs it in under Settings → Backends."

    Pipeline.append_run_events(run.id, os_process.id, [line])
    Phoenix.PubSub.broadcast(Rail.PubSub, "run:#{run.id}", {:run_changed, run.id})
    os_process
  end
end
