defmodule Rail.Tools.Utils.StartSandbox do
  @moduledoc false

  import Ecto.Query

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxContainer

  @doc """
  Makes sure `os_process`'s task has a pod, and returns `{:ok, sandbox}`, or `{:error, reason}` when none could be
  made. A task has one sandbox, its claim kept between pods. A live one is used as it is; one with no pod gets one,
  asking the cluster for `os_process`'s CPUs and memory, with the containers its branch's `.rail/sandbox.yml` declares
  beside it. It carries no account's login: Claude reaches its account through Rail's proxy, whatever account each
  turn is on. `os_process` carries its task down to the project.
  """
  def start_sandbox(%OsProcess{task: %Task{project: %Project{} = project} = task} = os_process) do
    with {:ok, image} <- image(project) do
      sandbox =
        Repo.one(from s in Sandbox, where: s.task_id == ^task.id and s.status != :ended) || insert(task, image)

      if Sandbox.live?(sandbox), do: {:ok, sandbox}, else: start(sandbox, os_process, task, image)
    end
  end

  defp image(%Project{sandbox_image: image}) when is_binary(image) and image != "", do: {:ok, image}

  defp image(%Project{name: name}),
    do: {:error, "#{name} has no sandbox image, so nothing can run for it. Set one under Settings › Projects."}

  defp insert(%Task{} = task, image) do
    id = UXID.generate!(prefix: "sbx")

    %Sandbox{id: id, task_id: task.id}
    |> Sandbox.changeset(%{status: :stopped, image: image, volume: KubeEngine.volume_name(id)})
    |> Repo.insert!()
  end

  # The pod's runner dials Rail's socket; its checkout comes from the task's repo, its image's checkout seeding it.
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
