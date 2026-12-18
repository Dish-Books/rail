defmodule Rail.Git.Actions.EnsureCloneTest do
  use Rail.DataCase, async: true

  import Rail.Git.Utils.WithCloneLock

  alias Rail.Git
  alias Rail.GitHub.Client
  alias Rail.Projects.Schemas.Project

  setup do
    stub(Git, :ensure_clone, &call_original(Git, :ensure_clone, [&1]))
    unique = System.unique_integer([:positive])

    project = %Project{
      id: "prj_ensure_clone_#{unique}",
      github_repo: "example/ensure-#{unique}",
      github_installation_id: 47_064,
      default_branch: "main"
    }

    on_exit(fn -> File.rm_rf(Project.clone_path(project)) end)
    %{project: project, origin: Path.join(Rail.github_git_url(), "example/ensure-#{unique}.git")}
  end

  test "clones a project Rail has no clone of from GitHub, with a token minted for the project", %{
    project: project,
    origin: origin
  } do
    create_temp_git_repo(dir: origin)

    Req.Test.expect(Client, fn conn ->
      assert conn.request_path == "/app/installations/47064/access_tokens"
      Req.Test.json(conn, %{"token" => "ghs_token"})
    end)

    clone = Project.clone_path(project)
    assert {:ok, ^clone} = Git.ensure_clone(project)
    assert git!(clone, ["rev-parse", "origin/main"]) == git!(origin, ["rev-parse", "main"])
    refute File.exists?(clone <> ".new")
  end

  test "gives a clone already there as it is, asking GitHub nothing, even while a fetch holds it", %{
    project: project,
    origin: origin
  } do
    create_temp_git_repo(dir: origin)
    Req.Test.expect(Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))
    clone = Project.clone_path(project)
    assert {:ok, ^clone} = Git.ensure_clone(project)

    test = self()

    hold = fn ->
      send(test, :held)
      receive do: (:release -> :ok)
    end

    holder = spawn_link(fn -> with_clone_lock(clone, hold) end)
    assert_receive :held

    assert {:ok, ^clone} = Git.ensure_clone(project)
    send(holder, :release)
  end

  test "says what git said when the clone fails, and leaves nothing half made", %{project: project} do
    Req.Test.expect(Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))

    assert {:error, reason} = Git.ensure_clone(project)
    assert reason =~ project.github_repo
    refute File.exists?(Project.clone_path(project))
    refute File.exists?(Project.clone_path(project) <> ".new")
  end

  test "passes on GitHub refusing a token as it came", %{project: project} do
    Req.Test.expect(Client, &(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})))

    assert {:error, {:github_api_error, 404, _body}} = Git.ensure_clone(project)
  end
end
