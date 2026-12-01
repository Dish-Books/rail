defmodule Rail.Tools.Actions.EndTaskSandboxTest do
  # The cluster's API is answered with `Req.Test.expect/2`, one call at a time.
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Tools
  alias Rail.Tools.Clients.Kube
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.Sandbox

  @moduletag :real_spawn

  setup {Req.Test, :verify_on_exit!}

  setup %{project: project} do
    stub(Rail, :goth_enabled?, fn -> true end)
    stub(Goth, :fetch, fn Rail.Goth -> {:ok, %Goth.Token{token: "ya29.rail"}} end)
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Ending"})
    {:ok, task} = Pipeline.create_task(issue, :review)
    %{task: task}
  end

  test "takes the pod and the claim away, and keeps the row as ended", %{task: task} do
    live =
      Repo.insert!(%Sandbox{
        task_id: task.id,
        image: "i",
        volume: "rail-v1",
        status: :running,
        container_id: "rail-v1-x1"
      })

    Req.Test.expect(Kube, fn conn ->
      assert {"DELETE", "/api/v1/namespaces/rail-sandboxes/pods/rail-v1-x1"} = {conn.method, conn.request_path}
      Req.Test.json(conn, %{})
    end)

    Req.Test.expect(Kube, fn conn ->
      assert {"DELETE", "/api/v1/namespaces/rail-sandboxes/persistentvolumeclaims/rail-v1"} =
               {conn.method, conn.request_path}

      Req.Test.json(conn, %{})
    end)

    assert :ok = Tools.end_task_sandbox(task)
    assert %Sandbox{status: :ended, container_id: nil, token_hash: nil, ended_at: %DateTime{}} = Repo.reload!(live)
  end

  test "a stopped sandbox has only its claim to take away", %{task: task} do
    stopped = Repo.insert!(%Sandbox{task_id: task.id, image: "i", volume: "rail-v2", status: :stopped})

    Req.Test.expect(Kube, fn conn ->
      assert {"DELETE", "/api/v1/namespaces/rail-sandboxes/persistentvolumeclaims/rail-v2"} =
               {conn.method, conn.request_path}

      Req.Test.json(conn, %{})
    end)

    assert :ok = Tools.end_task_sandbox(task)
    assert %Sandbox{status: :ended} = Repo.reload!(stopped)
  end

  test "a pod and claim the cluster no longer has are ended all the same", %{task: task} do
    left =
      Repo.insert!(%Sandbox{
        task_id: task.id,
        image: "i",
        volume: "rail-v3",
        status: :running,
        container_id: "rail-v3-x1"
      })

    Req.Test.expect(Kube, 2, &(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "not found"})))

    assert :ok = Tools.end_task_sandbox(task)
    assert %Sandbox{status: :ended} = Repo.reload!(left)
  end

  test "a task that never had a sandbox has nothing to end", %{task: task} do
    assert :ok = Tools.end_task_sandbox(task)
  end

  test "every Mac the task was lent deletes its user, and its grants are released", %{task: %{id: task_id} = task} do
    {host, _token} = mac_host()
    {offline, _token} = mac_host()
    connect_host(host.id, self())
    later = DateTime.shift(DateTime.utc_now(), hour: 1)

    for {lent, serial} <- [{host, 1}, {offline, 2}] do
      %MacGrant{task_id: task.id, host_id: lent.id, sandbox_id: task.id}
      |> MacGrant.changeset(%{serial: serial, expires_at: later})
      |> Repo.insert!()
    end

    assert :ok = Tools.end_task_sandbox(task)

    assert_receive {:host_got, {:tell, "delete", %{sandbox: ^task_id}}}
    assert [] = Repo.all(from g in MacGrant, where: g.task_id == ^task.id and is_nil(g.released_at))
  end
end
