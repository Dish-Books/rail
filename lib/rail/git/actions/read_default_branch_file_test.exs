defmodule Rail.Git.Actions.ReadDefaultBranchFileTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.GitHub.Client
  alias Rail.Projects.Schemas.Project

  setup do
    remote = create_temp_git_repo(prefix: "rail_read_remote")
    File.mkdir_p!(Path.join(remote, ".rail/prompts"))
    File.write!(Path.join(remote, ".rail/prompts/engineer.md"), "Merged prompt.\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "add prompt"])

    project = %Project{id: "prj_read_#{System.unique_integer([:positive])}", default_branch: "main"}
    clone = create_temp_git_repo(dir: Project.clone_path(project))
    git!(clone, ["remote", "add", "origin", remote])
    git!(clone, ["fetch", "origin", "main"])

    %{project: project, remote: remote, clone: clone}
  end

  test "returns the file as committed on the fetched default branch", %{project: project} do
    assert {:ok, "Merged prompt.\n"} = Git.read_default_branch_file(project, ".rail/prompts/engineer.md")
  end

  test "reads the fetched ref, not the clone's working tree", %{project: project, clone: clone} do
    File.mkdir_p!(Path.join(clone, ".rail/prompts"))
    File.write!(Path.join(clone, ".rail/prompts/engineer.md"), "Working tree.\n")

    assert {:ok, "Merged prompt.\n"} = Git.read_default_branch_file(project, ".rail/prompts/engineer.md")
  end

  test "fails for a path the default branch does not have, saying so", %{project: project} do
    assert {:error, message} = Git.read_default_branch_file(project, "missing.md")
    assert message =~ "does not exist"
  end

  test "fails for a file committed only on another branch", %{project: project, remote: remote, clone: clone} do
    git!(remote, ["checkout", "-b", "task-branch"])
    File.write!(Path.join(remote, ".rail/prompts/review.md"), "Unmerged.\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "unmerged prompt"])
    git!(clone, ["fetch", "origin", "task-branch"])

    assert {:error, _output} = Git.read_default_branch_file(project, ".rail/prompts/review.md")
  end

  test "fails for a clone that has never fetched the default branch" do
    project = %Project{id: "prj_read_unfetched_#{System.unique_integer([:positive])}", default_branch: "main"}
    create_temp_git_repo(dir: Project.clone_path(project))

    assert {:error, _output} = Git.read_default_branch_file(project, "tracked.txt")
  end

  test "clones a project Rail has no clone of, from GitHub with the project's token, then reads it" do
    stub(Git, :ensure_clone, &call_original(Git, :ensure_clone, [&1]))
    unique = System.unique_integer([:positive])
    project = %Project{id: "prj_read_cloned_#{unique}", github_repo: "example/read-#{unique}", default_branch: "main"}
    on_exit(fn -> File.rm_rf(Project.clone_path(project)) end)
    origin = create_temp_git_repo(dir: Path.join(Rail.github_git_url(), "example/read-#{unique}.git"))
    File.mkdir_p!(Path.join(origin, ".rail/prompts"))
    File.write!(Path.join(origin, ".rail/prompts/engineer.md"), "Cloned prompt.\n")
    git!(origin, ["add", "."])
    git!(origin, ["commit", "-m", "add prompt"])

    Req.Test.expect(Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))

    assert {:ok, "Cloned prompt.\n"} = Git.read_default_branch_file(project, ".rail/prompts/engineer.md")
    assert {:ok, "Cloned prompt.\n"} = Git.read_default_branch_file(project, ".rail/prompts/engineer.md")
  end

  test "fails for a project Rail has no clone of and cannot clone" do
    stub(Git, :ensure_clone, &call_original(Git, :ensure_clone, [&1]))
    Req.Test.stub(Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))

    project = %Project{
      id: "prj_read_missing_#{System.unique_integer([:positive])}",
      github_repo: "example/nowhere",
      github_installation_id: 1,
      default_branch: "main"
    }

    assert {:error, _output} = Git.read_default_branch_file(project, ".rail/prompts/engineer.md")
  end
end
