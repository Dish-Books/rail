defmodule Rail.Tools.Utils.StartSandbox do
  @moduledoc false

  import Ecto.Query
  import Rail.Tools.Utils.StopSandbox

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.RunnerSocket
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxContainer

  @doc """
  Makes sure `os_process`'s task has a pod, and returns `{:ok, sandbox}`, or `{:error, reason}` when none could be
  made. A live sandbox is used as it is unless its pod went or failed, when it gets a new pod at once on the claim it
  keeps, with the CPUs and memory `os_process` asks for and the containers its branch's `.rail/sandbox.yml` declares.
  """
  def start_sandbox(%OsProcess{task: %Task{project: %Project{} = project} = task} = os_process) do
    with {:ok, image} <- image(project) do
      sandbox =
        Repo.one(from s in Sandbox, where: s.task_id == ^task.id and s.status != :ended) || insert(task, image)

      case live(sandbox) do
        {:ok, live} -> {:ok, live}
        {:stopped, stopped} -> start(stopped, os_process, task, image)
      end
    end
  end

  defp live(%Sandbox{} = sandbox) do
    cond do
      not Sandbox.live?(sandbox) -> {:stopped, sandbox}
      is_pid(RunnerSocket.whereis(sandbox.id)) -> {:ok, sandbox}
      gone = gone(sandbox) -> {:stopped, stop_sandbox(sandbox, gone)}
      true -> {:ok, sandbox}
    end
  end

  defp gone(%Sandbox{container_id: pod}) do
    case KubeEngine.pod(pod) do
      {:ok, body} -> failed(KubeEngine.pod_state(body))
      {:error, {:kube_api_error, 404, _body}} -> "Its pod was gone."
      {:error, _unknown} -> nil
    end
  end

  defp failed({:failed, why}), do: "Its pod failed: #{why}"
  defp failed(_running_or_waiting), do: nil

  defp image(%Project{sandbox_image: image}) when is_binary(image) and image != "", do: {:ok, image}

  defp image(%Project{name: name}),
    do: {:error, "#{name} has no sandbox image, so nothing can run for it. Set one under Settings › Projects."}

  defp insert(%Task{} = task, image) do
    id = UXID.generate!(prefix: "sbx")

    %Sandbox{id: id, task_id: task.id}
    |> Sandbox.changeset(%{status: :stopped, image: image, volume: KubeEngine.volume_name(id)})
    |> Repo.insert!()
  end

  defp start(%Sandbox{} = sandbox, %OsProcess{} = os_process, %Task{} = task, image) do
    token = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    requests = %{cpus: os_process.reserved_cpus || 1, memory_gb: os_process.reserved_memory_gb || 4}
    sandbox = %{sandbox | image: image}

    with {:ok, containers} <- containers(task),
         {:ok, pod} <- KubeEngine.start(sandbox, task, token, requests, containers) do
      sandbox
      |> Sandbox.changeset(%{
        status: :starting,
        image: image,
        container_id: pod,
        token_hash: :crypto.hash(:sha256, token),
        note: nil,
        reserved_cpus: requests.cpus,
        reserved_memory_gb: requests.memory_gb,
        started_at: DateTime.utc_now(),
        connected_at: nil,
        ready_at: nil,
        stopped_at: nil
      })
      |> Repo.update()
    else
      {:error, reason} -> {:error, KubeEngine.describe(reason)}
    end
  end

  defp containers(%Task{} = task) do
    case Git.read_branch_file(task, SandboxContainer.path()) do
      {:ok, text} -> SandboxContainer.parse(text)
      {:error, :missing} -> {:ok, []}
      {:error, reason} -> {:error, "Could not read #{SandboxContainer.path()} on the task's branch: #{reason}"}
    end
  end
end
