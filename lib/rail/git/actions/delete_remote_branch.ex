defmodule Rail.Git.Actions.DeleteRemoteBranch do
  @moduledoc false

  import Ecto.Query
  import Rail.Git.Utils.WithCloneLock

  alias Rail.Git
  alias Rail.Git.Schemas.BranchPush
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools

  @timeout_ms to_timeout(minute: 5)

  @doc """
  Deletes `branch` from `origin` with the credentials Rail pushes with, and forgets the tips Rail pushed to it. A
  branch the remote does not have, such as one never pushed, counts as deleted.
  """
  def delete_remote_branch(%Project{id: project_id} = project, branch) when is_binary(branch) do
    with {:ok, clone_path} <- Git.ensure_clone(project) do
      push = &with_clone_lock(clone_path, fn -> push_delete(clone_path, branch, &1) end)
      pushed = Git.with_credential_env(project, push)

      deleted =
        case pushed do
          {_output, 0} ->
            :ok

          # coveralls-ignore-next-line (a delete that runs for five minutes)
          {:error, :timeout} ->
            {:error, "The delete was still running after five minutes, so it was stopped."}

          {output, code} when is_binary(output) and is_integer(code) ->
            if output =~ "remote ref does not exist", do: :ok, else: {:error, String.trim(output)}

          # coveralls-ignore-next-line (git itself could not be started)
          {:error, reason} ->
            {:error, reason}
        end

      if deleted == :ok,
        do: Repo.delete_all(from p in BranchPush, where: p.project_id == ^project_id and p.branch == ^branch)

      deleted
    end
  end

  defp push_delete(clone_path, branch, env) do
    Tools.run("git", ["push", "origin", "--delete", branch],
      cd: clone_path,
      env: env,
      stderr_to_stdout: true,
      timeout: @timeout_ms
    )
  end
end
