defmodule Rail.Git.Workers.RestoreTaskRepoTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Git
  alias Rail.Git.Workers.RestoreTaskRepo
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools
  alias Rail.Tools.Schemas.Sandbox

  setup do
    %{task: task, repo: repo, checkout: checkout} = context = create_task_checkout()
    git!(checkout, ["commit", "--allow-empty", "-m", "work only the sandbox has"])
    File.rm_rf!(repo)
    Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")
    Map.put(context, :job, %Oban.Job{args: %{"task_id" => task.id}, inserted_at: DateTime.utc_now()})
  end

  test "a task's git read while Rail's disk has lost its repository reads as nothing, and queues it made again", %{
    task: %Task{id: task_id} = task
  } do
    reject(Tools, :call_sandbox, 3)

    assert Git.branch_fingerprint(task) == nil
    assert Git.branch_fingerprint(task) == nil
    assert [%Oban.Job{args: %{"task_id" => ^task_id}}] = all_enqueued(worker: RestoreTaskRepo)
  end

  test "makes the repository again and has the running sandbox sync its work into it", %{
    task: %Task{id: task_id} = task,
    repo: repo,
    checkout: checkout,
    job: job
  } do
    running_sandbox(task_id)

    assert :ok = RestoreTaskRepo.perform(job)
    assert git!(repo, ["rev-parse", "refs/heads/#{task.branch_name}"]) == git!(checkout, ["rev-parse", "HEAD"])
    assert_receive {:pipeline_changed, ^task_id}
  end

  test "gives a stopped sandbox a pod and waits for it, without syncing yet", %{task: task, repo: repo, job: job} do
    sandbox = task.id |> running_sandbox() |> Sandbox.changeset(%{status: :stopped}) |> Repo.update!()
    reject(Tools, :call_sandbox, 3)
    expect(Tools, :start_task_sandbox, fn %Task{id: id} when id == task.id -> {:ok, sandbox} end)

    assert {:snooze, 10} = RestoreTaskRepo.perform(job)
    assert File.dir?(repo)
  end

  test "waits on a sandbox whose pod is starting", %{task: task, job: job} do
    task.id |> running_sandbox() |> Sandbox.changeset(%{status: :starting}) |> Repo.update!()
    reject(Tools, :start_task_sandbox, 1)

    assert {:snooze, 10} = RestoreTaskRepo.perform(job)
  end

  test "gives up on a pod that never comes up", %{task: task, job: job} do
    task.id |> running_sandbox() |> Sandbox.changeset(%{status: :starting}) |> Repo.update!()
    long_ago = DateTime.add(DateTime.utc_now(), -Rail.k8s_ready_ms() - 1_000, :millisecond)

    assert {:cancel, "The task's sandbox did not come up to sync its checkout."} =
             RestoreTaskRepo.perform(%{job | inserted_at: long_ago})
  end

  test "says why a stopped sandbox could not get a pod", %{task: task, job: job} do
    task.id |> running_sandbox() |> Sandbox.changeset(%{status: :stopped}) |> Repo.update!()
    expect(Tools, :start_task_sandbox, fn _task -> {:error, "no sandbox image"} end)

    assert {:error, "no sandbox image"} = RestoreTaskRepo.perform(job)
  end

  test "a task with no sandbox gets its repository as origin and the default branch have it", %{
    task: %Task{id: task_id} = task,
    repo: repo,
    job: job
  } do
    assert :ok = RestoreTaskRepo.perform(job)
    assert git!(repo, ["rev-parse", "refs/heads/#{task.branch_name}"]) == git!(repo, ["rev-parse", "origin/main"])
    assert_receive {:pipeline_changed, ^task_id}
  end

  test "leaves a cleaned-up task's repository gone", %{task: task, repo: repo, job: job} do
    {:ok, _cleaned} = Pipeline.update_task(task, %{cleaned_up_at: DateTime.utc_now()})

    assert :ok = RestoreTaskRepo.perform(job)
    refute File.exists?(repo)
  end

  test "cancels a restore whose branch origin no longer has, and the next read queues none for an hour", %{
    task: task,
    repo: repo,
    job: job
  } do
    {:ok, task} = Pipeline.update_task(task, %{pr_number: 7})

    assert {:cancel, reason} = RestoreTaskRepo.perform(job)
    assert reason =~ "couldn't find remote ref refs/heads/#{task.branch_name}"
    refute File.exists?(repo)

    {:ok, cancelled} = Oban.insert(RestoreTaskRepo.new(%{task_id: task.id}))
    Repo.update!(Ecto.Changeset.change(cancelled, state: "cancelled", cancelled_at: DateTime.utc_now()))
    reject(Tools, :call_sandbox, 3)

    assert Git.branch_fingerprint(task) == nil
    assert all_enqueued(worker: RestoreTaskRepo) == []
  end

  test "says why the repository could not be made", %{project: project, job: job} do
    File.rm_rf!(Project.clone_path(project))
    File.mkdir_p!(Project.clone_path(project))

    assert {:error, reason} = RestoreTaskRepo.perform(job)
    assert reason =~ "not a git repository"
  end
end
