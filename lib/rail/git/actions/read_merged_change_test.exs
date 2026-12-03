defmodule Rail.Git.Actions.ReadMergedChangeTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.GitHub.Client
  alias Rail.Projects.Schemas.Project

  setup do
    remote = create_temp_git_repo(prefix: "rail_merged_remote")

    project = %Project{
      id: "prj_merged_#{System.unique_integer([:positive])}",
      github_installation_id: 47_061,
      default_branch: "main"
    }

    clone = create_temp_git_repo(dir: Project.clone_path(project))
    git!(clone, ["remote", "add", "origin", remote])
    Req.Test.stub(Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))

    %{project: project, remote: remote}
  end

  test "fetches a squashed merge the clone has not seen and shows its change", %{project: project, remote: remote} do
    File.write!(Path.join(remote, "export.ex"), "six icons\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "Export keeps icons"])
    sha = String.trim(git!(remote, ["rev-parse", "HEAD"]))

    assert {:ok, change} = Git.read_merged_change(project, sha)
    assert change =~ "Export keeps icons"
    assert change =~ "+six icons"
  end

  test "shows a merge commit's change against the branch it was merged into", %{project: project, remote: remote} do
    git!(remote, ["checkout", "--quiet", "-b", "feature"])
    File.write!(Path.join(remote, "import.ex"), "keeps tax codes\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "Import keeps tax codes"])
    git!(remote, ["checkout", "--quiet", "main"])
    git!(remote, ["merge", "--quiet", "--no-ff", "-m", "Merge feature", "feature"])
    sha = String.trim(git!(remote, ["rev-parse", "HEAD"]))

    assert {:ok, change} = Git.read_merged_change(project, sha)
    assert change =~ "+keeps tax codes"
  end

  test "fails for a commit the default branch does not have", %{project: project} do
    assert {:error, message} = Git.read_merged_change(project, "3c9a1f0e2b")
    assert message =~ "3c9a1f0e2b"
  end

  test "fails when the default branch cannot be fetched", %{project: project} do
    assert {:error, _output} = Git.read_merged_change(%{project | default_branch: "gone"}, "3c9a1f0e2b")
  end
end
