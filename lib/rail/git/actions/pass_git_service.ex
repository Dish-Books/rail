defmodule Rail.Git.Actions.PassGitService do
  @moduledoc false

  alias Rail.Tools

  @doc """
  The command a pass's sandbox fetches its checkout from: `git upload-pack` on the clone of the default branch Rail
  made for the pass at `path`, with the clone's own branches hidden, so the runner takes `origin`'s, which Rail has
  just fetched. A pass writes nothing back, so nothing else is served. Returns `{executable, args, env}`, or
  `{:error, :unsupported}`.
  """
  def pass_git_service(path, "git-upload-pack") when is_binary(path) do
    Tools.build_command("git", ["-c", "uploadpack.hideRefs=refs/heads", "upload-pack", "--strict", path], cd: path)
  end

  def pass_git_service(_path, _service), do: {:error, :unsupported}
end
