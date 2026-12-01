defmodule Rail.Git.Actions.PassGitServiceTest do
  use Rail.DataCase, async: true

  alias Rail.Git

  test "serves a pass's checkout from Rail's clone with its own branches hidden, and nothing else" do
    path = "/tmp/pass-clone"

    assert {git, ["-c", "uploadpack.hideRefs=refs/heads", "upload-pack", ^path], env} =
             Git.pass_git_service(path, "git-upload-pack")

    assert Path.basename(git) == "git"
    assert env["GIT_CONFIG_PARAMETERS"] =~ "'core.hooksPath'='/dev/null'"

    assert {:error, :unsupported} = Git.pass_git_service(path, "git-receive-pack")
  end

  test "serves a pass's checkout that is a worktree of the project's clone" do
    repo = create_temp_git_repo(prefix: "rail_pass_git")
    worktree = Path.join(repo, ".worktrees/triage-tth_1")
    git!(repo, ["update-ref", "refs/remotes/origin/main", "main"])
    git!(repo, ["worktree", "add", "--detach", worktree, "main"])

    {git, args, env} = Git.pass_git_service(worktree, "git-upload-pack")
    # Only the refs, not a whole fetch: the flag goes before the directory.
    {out, status} = System.cmd(git, List.insert_at(args, -2, "--advertise-refs"), env: env, cd: worktree)

    assert status == 0, out
    assert out =~ "refs/remotes/origin/main"
    refute out =~ "refs/heads/"
  end
end
