defmodule Rail.Git do
  @moduledoc """
  Public context for Git: the checkout a run works in, the identity its agent
  commits as, and the diff a human reads it back as.

  Each task has a bare repository of Rail's own beside its checkout, which no sandbox
  can write: the sandbox's checkout syncs its branch and uncommitted work into it, and
  every git read Rail makes about the task runs there. The agent commits in the
  checkout itself, as the ticket's owner and signed with their key, which Rail keeps.
  Pushing stays Rail's, since the credential is the project's. The clone's `.env`
  is the project's, and reaches every task's checkout once it is set up.
  Reading the result is the other half of the same thing, so parsing a diff and
  remembering who has read which file of it live here too.
  """

  alias Rail.Git.Actions

  defdelegate git_repo?(path), to: Actions.GitRepo
  defdelegate ensure_clone(clone_url, clone_path), to: Actions.EnsureClone
  defdelegate get_or_create_worktree(project, task), to: Actions.GetOrCreateWorktree
  defdelegate checkout_detached_worktree(project, worktree_path), to: Actions.CheckoutDetachedWorktree
  defdelegate remove_worktree(repo_path, worktree_path, opts \\ []), to: Actions.RemoveWorktree
  defdelegate remove_task_checkout(project, task), to: Actions.RemoveTaskCheckout
  defdelegate delete_branch(repo_path, branch, opts \\ []), to: Actions.DeleteBranch
  defdelegate branch_fingerprint(task), to: Actions.BranchFingerprint
  defdelegate content_fingerprint(task), to: Actions.ContentFingerprint

  defdelegate worktree_dirty?(task), to: Actions.WorktreeDirty
  defdelegate list_changed_paths(task), to: Actions.ListChangedPaths
  defdelegate load_branch_history(task, rounds \\ []), to: Actions.LoadBranchHistory
  defdelegate branch_unpushed?(task), to: Actions.BranchUnpushed
  defdelegate commits_since(task, sha), to: Actions.CommitsSince
  defdelegate list_round_paths(task, round_change), to: Actions.ListRoundPaths
  defdelegate list_diff_paths(task, from, to \\ nil), to: Actions.ListDiffPaths
  defdelegate base_status(task, base_branch), to: Actions.BaseStatus
  defdelegate branch_changed?(task), to: Actions.BranchChanged
  defdelegate push_branch(scope, task, commit), to: Actions.PushBranch
  defdelegate check_push(task), to: Actions.CheckPush
  defdelegate write_checkout_config(project, task), to: Actions.WriteCheckoutConfig
  defdelegate checkout_params(project, task), to: Actions.CheckoutParams
  defdelegate sync_checkout(task, opts \\ []), to: Actions.SyncCheckout
  defdelegate sign_commit(task, payload), to: Actions.SignCommit
  defdelegate check_push_refs(task, ref_updates), to: Actions.CheckPushRefs
  defdelegate git_service(task, service), to: Actions.GitService
  defdelegate pass_git_service(path, service), to: Actions.PassGitService
  defdelegate credential_env(project), to: Actions.CredentialEnv
  defdelegate ci_env(project, task), to: Actions.CiEnv
  defdelegate fetch_default_branch(project, target), to: Actions.FetchDefaultBranch
  defdelegate copy_default_branch(project, target), to: Actions.CopyDefaultBranch
  defdelegate fast_forward_branch(project, task), to: Actions.FastForwardBranch
  defdelegate fetch_branch(project, repo_path, branch), to: Actions.FetchBranch
  defdelegate delete_remote_branch(project, branch), to: Actions.DeleteRemoteBranch
  defdelegate read_default_branch_file(project, path), to: Actions.ReadDefaultBranchFile
  defdelegate list_default_branch_files(project, directory), to: Actions.ListDefaultBranchFiles
  defdelegate list_default_branch_paths(project, paths), to: Actions.ListDefaultBranchPaths
  defdelegate list_branch_paths(task, paths), to: Actions.ListBranchPaths
  defdelegate read_env_file(project), to: Actions.ReadEnvFile
  defdelegate save_env_file(project, content), to: Actions.SaveEnvFile
  defdelegate copy_env_file(project, task), to: Actions.CopyEnvFile

  # `filter` is `:branch`, `:uncommitted`, or `{:commit, sha}` for one commit against its first parent.
  defdelegate load_diff(scope, task, filter \\ :branch, previous_files \\ []), to: Actions.LoadDiff
  defdelegate load_diff_hunks(scope, task, ranges), to: Actions.LoadDiffHunks
  defdelegate read_diff_image(task, path, side, filter), to: Actions.ReadDiffImage

  defdelegate expand_diff_gap(task, path, gap_index, start_line, end_line, revision \\ :worktree),
    to: Actions.ExpandDiffGap

  defdelegate list_viewed_files(scope, task, document), to: Actions.ListViewedFiles
  defdelegate set_file_viewed(scope, task, document, path, digest, viewed), to: Actions.SetFileViewed
  defdelegate delete_viewed_files(task), to: Actions.DeleteViewedFiles
end
