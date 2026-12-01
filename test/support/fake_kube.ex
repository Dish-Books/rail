defmodule RailTest.FakeKube do
  @moduledoc """
  A fake Kubernetes API server, enough of one for the k8s engine: pods, PersistentVolumeClaims, nodes and the version,
  kept in an Agent of the test's own and answered through `Req.Test`. Rail reaches it as its Google identity: Goth is
  stubbed to hand out `token/0`, and a request without it is a 401. It tells the test `{:kube, method, path, body}`
  for every request, and holds:

  - `pods` and `pvcs` by name, as Rail made them; a new pod gets the status `pod_status` gives it (ready by default,
    its runner and Postgres running);
  - `nodes`, which `list_nodes` answers with whatever their labels;
  - `down`: when true every request is a 503.
  """

  @ready %{
    "phase" => "Running",
    "conditions" => [%{"type" => "PodScheduled", "status" => "True"}, %{"type" => "Ready", "status" => "True"}],
    "initContainerStatuses" => [
      %{"name" => "rail-runner", "state" => %{"terminated" => %{"exitCode" => 0, "reason" => "Completed"}}}
    ],
    "containerStatuses" => [
      %{"name" => "runner", "state" => %{"running" => %{}}},
      %{"name" => "postgres", "state" => %{"running" => %{}}}
    ]
  }

  @token "goth-token"

  @doc "A pod's status once its runner and Postgres run and Postgres answers."
  def ready, do: @ready

  @doc "The Google access token Goth hands Rail in the fake, which the fake API server takes."
  def token, do: @token

  @doc """
  A node of the sandbox pool, of `cpu` and `memory` allocatable, arm64, Ready and schedulable unless `opts` (`arch`,
  `ready`, `unschedulable`) say otherwise.
  """
  def node(name, cpu, memory, opts \\ []) do
    %{
      "metadata" => %{
        "name" => name,
        "labels" => %{
          "cloud.google.com/gke-nodepool" => "rail-sandboxes",
          "kubernetes.io/arch" => Keyword.get(opts, :arch, "arm64")
        }
      },
      "spec" => %{"unschedulable" => Keyword.get(opts, :unschedulable, false)},
      "status" => %{
        "allocatable" => %{"cpu" => cpu, "memory" => memory},
        "conditions" => [%{"type" => "Ready", "status" => if(Keyword.get(opts, :ready, true), do: "True", else: "False")}]
      }
    }
  end

  @doc """
  Starts the fake for the calling test and stubs `Rail.Tools.Clients.Kube` with it, and Goth with a token for it.
  Returns its Agent.
  """
  def start(state \\ %{}) do
    owner = self()
    Mimic.stub(Rail, :goth_enabled?, fn -> true end)
    Mimic.stub(Goth, :fetch, fn Rail.Goth -> {:ok, %Goth.Token{token: @token}} end)

    {:ok, agent} =
      Agent.start_link(fn ->
        Map.merge(
          %{pods: %{}, pvcs: %{}, nodes: [], down: false, pod_status: fn _pod -> @ready end, next: 1},
          state
        )
      end)

    Req.Test.stub(Rail.Tools.Clients.Kube, &call(&1, agent, owner))
    agent
  end

  @doc "Changes the fake's state."
  def update(agent, fun), do: Agent.update(agent, fun)

  def get(agent, key), do: Agent.get(agent, &Map.fetch!(&1, key))

  @doc "Puts a pod as the cluster has it, as one left from before."
  def put_pod(agent, name, labels, status \\ @ready, created_at \\ ~U[2026-01-01 00:00:00Z]) do
    pod = %{
      "metadata" => %{"name" => name, "labels" => labels, "creationTimestamp" => DateTime.to_iso8601(created_at)},
      "spec" => %{"containers" => []},
      "status" => status
    }

    update(agent, &put_in(&1, [:pods, name], pod))
  end

  defp call(conn, agent, owner) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    body = if raw == "", do: nil, else: Jason.decode!(raw)
    conn = Plug.Conn.fetch_query_params(conn)
    send(owner, {:kube, conn.method, conn.request_path, body})

    cond do
      get(agent, :down) ->
        conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"kind" => "Status", "message" => "the cluster is down"})

      Plug.Conn.get_req_header(conn, "authorization") != ["Bearer #{@token}"] ->
        status(conn, 401, "Unauthorized")

      true ->
        answer(conn, String.split(conn.request_path, "/", trim: true), body, agent)
    end
  end

  defp answer(%{method: "GET"} = conn, ["version"], _body, _agent),
    do: Req.Test.json(conn, %{"major" => "1", "minor" => "33", "gitVersion" => "v1.33.4-gke.1"})

  defp answer(%{method: "GET"} = conn, ["api", "v1", "nodes"], _body, agent) do
    wanted = for label <- String.split(conn.query_params["labelSelector"], ","), do: String.split(label, "=", parts: 2)

    nodes =
      for node <- get(agent, :nodes),
          Enum.all?(wanted, fn [key, value] -> node["metadata"]["labels"][key] == value end),
          do: node

    Req.Test.json(conn, %{"kind" => "NodeList", "items" => nodes})
  end

  defp answer(%{method: "POST"} = conn, ["api", "v1", "namespaces", _ns, "persistentvolumeclaims"], body, agent) do
    name = body["metadata"]["name"]

    if Map.has_key?(get(agent, :pvcs), name) do
      status(conn, 409, "persistentvolumeclaims \"#{name}\" already exists")
    else
      update(agent, &put_in(&1, [:pvcs, name], body))
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(body)
    end
  end

  defp answer(%{method: "DELETE"} = conn, ["api", "v1", "namespaces", _ns, "persistentvolumeclaims", name], _body, agent),
    do: delete(conn, agent, :pvcs, name)

  defp answer(%{method: "POST"} = conn, ["api", "v1", "namespaces", _ns, "pods"], body, agent) do
    pod =
      Agent.get_and_update(agent, fn state ->
        name = body["metadata"]["generateName"] <> "x#{state.next}"

        pod =
          body
          |> put_in(["metadata", "name"], name)
          |> put_in(["metadata", "creationTimestamp"], DateTime.to_iso8601(DateTime.utc_now()))

        pod = if status = state.pod_status.(pod), do: Map.put(pod, "status", status), else: pod
        {pod, %{state | pods: Map.put(state.pods, name, pod), next: state.next + 1}}
      end)

    conn |> Plug.Conn.put_status(201) |> Req.Test.json(Map.delete(pod, "status"))
  end

  defp answer(%{method: "GET"} = conn, ["api", "v1", "namespaces", _ns, "pods"], _body, agent) do
    key = conn.query_params["labelSelector"]
    pods = for {_name, pod} <- get(agent, :pods), Map.has_key?(pod["metadata"]["labels"] || %{}, key), do: pod
    Req.Test.json(conn, %{"kind" => "PodList", "items" => pods})
  end

  defp answer(%{method: "GET"} = conn, ["api", "v1", "namespaces", _ns, "pods", name], _body, agent) do
    case get(agent, :pods) do
      %{^name => pod} -> Req.Test.json(conn, pod)
      _none -> status(conn, 404, "pods \"#{name}\" not found")
    end
  end

  defp answer(%{method: "DELETE"} = conn, ["api", "v1", "namespaces", _ns, "pods", name], _body, agent),
    do: delete(conn, agent, :pods, name)

  defp answer(
         %{method: "PATCH"} = conn,
         ["api", "v1", "namespaces", _ns, "pods", name, "ephemeralcontainers"],
         body,
         agent
       ) do
    [container] = body["spec"]["ephemeralContainers"]

    updated =
      Agent.get_and_update(agent, fn state ->
        case state.pods do
          %{^name => pod} ->
            pod =
              pod
              |> update_in(
                ["spec"],
                &Map.update(&1, "ephemeralContainers", [container], fn list -> List.insert_at(list, -1, container) end)
              )
              |> update_in(["status"], fn status ->
                running = %{"name" => container["name"], "state" => %{"running" => %{}}}
                Map.update(status, "ephemeralContainerStatuses", [running], &List.insert_at(&1, -1, running))
              end)

            {pod, put_in(state, [:pods, name], pod)}

          _none ->
            {nil, state}
        end
      end)

    if updated, do: Req.Test.json(conn, updated), else: status(conn, 404, "pods \"#{name}\" not found")
  end

  defp delete(conn, agent, kind, name) do
    deleted = Agent.get_and_update(agent, fn state -> Map.get_and_update(state, kind, &Map.pop(&1, name)) end)

    if deleted,
      do: Req.Test.json(conn, deleted),
      else: status(conn, 404, "#{kind} \"#{name}\" not found")
  end

  defp status(conn, code, message) do
    conn |> Plug.Conn.put_status(code) |> Req.Test.json(%{"kind" => "Status", "code" => code, "message" => message})
  end
end
