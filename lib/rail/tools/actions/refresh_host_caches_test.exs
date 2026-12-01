defmodule Rail.Tools.Actions.RefreshHostCachesTest do
  use Rail.DataCase, async: true

  alias Rail.Projects
  alias Rail.Tools

  setup do
    clone = create_temp_git_repo(prefix: "rail_host_cache")
    git!(clone, ["update-ref", "refs/remotes/origin/main", "HEAD"])
    {head, 0} = Tools.run("git", ["rev-parse", "HEAD"], cd: clone)
    key = "HC#{System.unique_integer([:positive])}"

    {:ok, %{id: project_id} = project} =
      Projects.create_project(system_scope(), %{
        name: "Caches",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        clone_path: clone,
        platform_settings: [%{platform: :ios, toolchain_command: "bin/setup"}]
      })

    %{project: project, project_id: project_id, clone: clone, head: String.trim(head)}
  end

  test "every connected Mac host is told to build the project's cache at its default branch's commit", %{
    project: project,
    project_id: project_id,
    head: head
  } do
    {connected, _token} = mac_host()
    {_offline, _token} = mac_host()
    {removed, _token} = mac_host()
    {:ok, _removed} = Tools.remove_sandbox_host(system_scope(), removed)
    connect_host(connected.id, self())
    connect_host(removed.id, self())

    assert :ok = Tools.refresh_host_caches(project)

    assert_receive {:host_got,
                    {:tell, "cache", %{project: ^project_id, commit: ^head, command: "bin/setup", containers: []}}}

    refute_receive {:host_got, _message}
  end

  test "the build gets the containers the project's sandboxes do, and a file Rail cannot read builds nothing", %{
    project: project,
    clone: clone
  } do
    {host, _token} = mac_host()
    connect_host(host.id, self())

    commit = fn text ->
      File.mkdir_p!(Path.join(clone, ".rail"))
      File.write!(Path.join(clone, ".rail/sandbox.yml"), text)
      git!(clone, ["add", ".rail"])
      git!(clone, ["commit", "-q", "-m", "Containers"])
      git!(clone, ["update-ref", "refs/remotes/origin/main", "HEAD"])
    end

    commit.("containers:\n  - {name: postgres, image: pgvector/pgvector:pg17-trixie, ports: [5432]}\n")
    assert :ok = Tools.refresh_host_caches(project)

    assert_receive {:host_got,
                    {:tell, "cache",
                     %{
                       containers: [%{name: "postgres", image: "pgvector/pgvector:pg17-trixie", ports: [5432]}],
                       ready_ms: _ms
                     }}}

    commit.("containers: {postgres: {}}\n")
    assert :ok = Tools.refresh_host_caches(project)
    refute_receive {:host_got, _message}
  end

  test "a project with no Mac setup command, or no fetched branch, has no cache", %{project: project} do
    {host, _token} = mac_host()
    connect_host(host.id, self())

    assert :ok = Tools.refresh_host_caches(%{project | platform_settings: []})
    assert :ok = Tools.refresh_host_caches(%{project | default_branch: "unfetched"})
    refute_receive {:host_got, _message}
  end

  test "the archive a host builds from is the project's default branch at that commit, and nothing else", %{
    project: project,
    clone: clone,
    head: head
  } do
    assert {:ok, ^clone} = Tools.host_archive_clone(project.id, head)
    assert Tools.host_archive_clone(project.id, String.duplicate("0", 40)) == nil
    assert Tools.host_archive_clone("prj_missing", head) == nil

    {:ok, inactive} = Projects.update_project(system_scope(), project, %{active: false})
    assert Tools.host_archive_clone(inactive.id, head) == nil
  end
end
