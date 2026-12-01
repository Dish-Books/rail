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

  test "takes the container, its sidecars and every disk away, and keeps the row as ended", %{task: task} do
    test_pid = self()

    Req.Test.stub(Docker, fn conn ->
      send(test_pid, {conn.method, conn.request_path, conn.query_string})

      # Its sidecars and volumes are found by its label, whatever its project named them.
      case {conn.method, conn.request_path} do
        {"GET", "/containers/json"} ->
          Req.Test.json(conn, [%{"Id" => "browser1"}, %{"Id" => "gotenberg1"}])

        {"GET", "/volumes"} ->
          Req.Test.json(conn, %{"Volumes" => [%{"Name" => "rail-v1-postgres-1a2b3c4d"}, %{"Name" => "rail-v1-postgres"}]})

        _delete ->
          Plug.Conn.send_resp(conn, 204, "")
      end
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
    sidecars = URI.encode_query(%{all: true, filters: Jason.encode!(%{label: ["dev.railai.sidecar=#{live.id}"]})})
    volumes = URI.encode_query(%{filters: Jason.encode!(%{label: ["dev.railai.task-sandbox=#{live.id}"]})})
    assert_received {"GET", "/containers/json", ^sidecars}
    assert_received {"DELETE", "/containers/browser1", "force=true"}
    assert_received {"DELETE", "/containers/gotenberg1", "force=true"}
    assert_received {"DELETE", "/containers/c1", "force=true"}
    assert_received {"DELETE", "/volumes/rail-v1", ""}
    assert_received {"DELETE", "/volumes/rail-v1-scratch", ""}
    assert_received {"GET", "/volumes", ^volumes}
    assert_received {"DELETE", "/volumes/rail-v1-postgres-1a2b3c4d", ""}
    # One a sandbox's Postgres kept before projects named their containers goes as well.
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
end
