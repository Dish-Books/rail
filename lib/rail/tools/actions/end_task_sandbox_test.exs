defmodule Rail.Tools.Actions.EndTaskSandboxTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Tools
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.Schemas.Sandbox

  setup %{project: project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Ending"})
    {:ok, task} = Pipeline.create_task(issue, :review)
    %{task: task}
  end

  test "takes the container and the disk away, and keeps the row as ended", %{task: task} do
    test_pid = self()

    Req.Test.stub(Docker, fn conn ->
      send(test_pid, {conn.method, conn.request_path, conn.query_string})
      Plug.Conn.send_resp(conn, 204, "")
    end)

    live =
      Repo.insert!(%Sandbox{
        task_id: task.id,
        engine: :docker,
        image: "i",
        volume: "rail-v1",
        status: :running,
        container_id: "c1"
      })

    assert :ok = Tools.end_task_sandbox(task)
    browser = "/containers/rail-#{live.id}-browser"
    postgres = "/containers/rail-#{live.id}-postgres"
    assert_received {"DELETE", ^browser, "force=true"}
    assert_received {"DELETE", ^postgres, "force=true"}
    assert_received {"DELETE", "/containers/c1", "force=true"}
    assert_received {"DELETE", "/volumes/rail-v1", ""}
    assert_received {"DELETE", "/volumes/rail-v1-scratch", ""}
    assert_received {"DELETE", "/volumes/rail-v1-postgres", ""}
    assert %Sandbox{status: :ended, container_id: nil, ended_at: %DateTime{}} = Repo.reload!(live)

    stopped = Repo.insert!(%Sandbox{task_id: task.id, engine: :docker, image: "i", volume: "rail-v2", status: :stopped})
    assert :ok = Tools.end_task_sandbox(task)
    refute_received {"DELETE", "/containers/" <> _id, _query}
    assert_received {"DELETE", "/volumes/rail-v2", ""}
    assert %Sandbox{status: :ended} = Repo.reload!(stopped)

    assert :ok = Tools.end_task_sandbox(task)
  end

  test "a Mac sandbox's rail-host deletes its user, and one offline is ended all the same", %{task: task} do
    {host, _token} = mac_host()
    connect_host(host.id, self())

    %Sandbox{id: mac_id} =
      mac = Repo.insert!(%Sandbox{task_id: task.id, host_id: host.id, engine: :mac, status: :running, volume: "/Users/a"})

    assert :ok = Tools.end_task_sandbox(task)
    assert_received {:host_call, "delete", %{sandbox: ^mac_id}}
    assert %Sandbox{status: :ended} = Repo.reload!(mac)

    {offline, _token} = mac_host()
    later = Repo.insert!(%Sandbox{task_id: task.id, host_id: offline.id, engine: :mac, status: :stopped})
    assert :ok = Tools.end_task_sandbox(task)
    assert %Sandbox{status: :ended} = Repo.reload!(later)
  end

  test "a k8s sandbox's pod and both its claims are deleted, and one the cluster no longer has is ended all the same",
       %{task: task} do
    kube = RailTest.FakeKube.start()
    host = k8s_host()
    RailTest.FakeKube.put_pod(kube, "rail-sbx-a-x1", %{"railai.dev/sandbox" => "sbx_a"})

    for claim <- ["rail-sbx-a", "rail-sbx-a-scratch"],
        do: RailTest.FakeKube.update(kube, &put_in(&1, [:pvcs, claim], %{}))

    live =
      Repo.insert!(%Sandbox{
        task_id: task.id,
        host_id: host.id,
        engine: :k8s,
        image: "registry.test/rail/rail-sandbox:1",
        volume: "rail-sbx-a",
        status: :running,
        container_id: "rail-sbx-a-x1"
      })

    assert :ok = Tools.end_task_sandbox(task)

    assert_received {:kube, "DELETE", "/api/v1/namespaces/rail-sandboxes/pods/rail-sbx-a-x1",
                     %{"gracePeriodSeconds" => 10}}

    assert RailTest.FakeKube.get(kube, :pods) == %{}
    assert RailTest.FakeKube.get(kube, :pvcs) == %{}
    assert %Sandbox{status: :ended, container_id: nil} = Repo.reload!(live)

    # Its pod and claims already gone, or a cluster that refuses, still end it: nothing of its checkout is kept.
    for down <- [false, true] do
      RailTest.FakeKube.update(kube, &%{&1 | down: down})

      left =
        Repo.insert!(%Sandbox{
          task_id: task.id,
          host_id: host.id,
          engine: :k8s,
          image: "i",
          volume: "rail-sbx-b",
          status: :running,
          container_id: "rail-sbx-b-x1"
        })

      assert :ok = Tools.end_task_sandbox(task)
      assert_received {:kube, "DELETE", "/api/v1/namespaces/rail-sandboxes/pods/rail-sbx-b-x1", _body}

      assert_received {:kube, "DELETE", "/api/v1/namespaces/rail-sandboxes/persistentvolumeclaims/rail-sbx-b-scratch",
                       nil}

      assert %Sandbox{status: :ended} = Repo.reload!(left)
    end
  end
end
