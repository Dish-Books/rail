defmodule Rail.Git.Actions.PassGitServiceTest do
  use Rail.DataCase, async: true

  alias Rail.Git

  test "serves a pass's checkout from Rail's clone with its own branches hidden, and nothing else" do
    path = "/tmp/pass-clone"

    assert {git, ["-c", "uploadpack.hideRefs=refs/heads", "upload-pack", "--strict", ^path], env} =
             Git.pass_git_service(path, "git-upload-pack")

    assert Path.basename(git) == "git"
    assert env["GIT_CONFIG_PARAMETERS"] =~ "'core.hooksPath'='/dev/null'"

    assert {:error, :unsupported} = Git.pass_git_service(path, "git-receive-pack")
  end
end
