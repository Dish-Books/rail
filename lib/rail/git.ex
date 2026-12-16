defmodule Rail.Git do
  @moduledoc """
  Public context for Git: the checkout a run works in, the identity its agent
  commits as, and the diff a human reads it back as.

  Each task has a bare repository of Rail's own beside its checkout, which no sandbox
  can write: the sandbox's checkout syncs its branch and uncommitted work into it, and
  every git read Rail makes about the task runs there. The agent commits in the
  checkout itself, as the ticket's owner and signed with their key, which Rail keeps.
  Pushing stays Rail's, since the credential is the project's, and each tip it pushes is recorded. The project's clone
  and every task's repository are caches Rail rebuilds when they are missing. The project's `.env` is kept on its row,
  and reaches every task's checkout once it is set up.
  Reading the result is the other half of the same thing, so parsing a diff and
  remembering who has read which file of it live here too.
  """

  use Rail.TracingDecorator

  alias Rail.Git.Actions

  @decorate_all span()

  defdelegate ensure_clone(project), to: Actions.EnsureClone
  defdelegate get_or_create_checkout(project, task), to: Actions.GetOrCreateCheckout
  defdelegate remove_task_checkout(project, task), to: Actions.RemoveTaskCheckout
  defdelegate delete_branch(repo_path, branch, opts \\ []), to: Actions.DeleteBranch
  defdelegate branch_fingerprint(task), to: Actions.BranchFingerprint
  defdelegate content_fingerprint(task), to: Actions.ContentFingerprint

  defdelegate checkout_dirty?(task), to: Actions.CheckoutDirty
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
  defdelegate checkout_params(project, task), to: Actions.CheckoutParams
  defdelegate sync_checkout(task, opts \\ []), to: Actions.SyncCheckout
  defdelegate sign_commit(task, payload), to: Actions.SignCommit
  defdelegate check_push_refs(task, ref_updates), to: Actions.CheckPushRefs
  defdelegate git_service(task, service), to: Actions.GitService
  defdelegate credential_env(project), to: Actions.CredentialEnv
  defdelegate with_credential_env(project, fun), to: Actions.CredentialEnv
  defdelegate ci_env(project, task), to: Actions.CiEnv
  defdelegate fetch_default_branch(project, target), to: Actions.FetchDefaultBranch
  defdelegate copy_default_branch(project, target), to: Actions.CopyDefaultBranch
  defdelegate fast_forward_branch(project, task), to: Actions.FastForwardBranch
  defdelegate fetch_branch(project, repo_path, branch), to: Actions.FetchBranch
  defdelegate delete_remote_branch(project, branch), to: Actions.DeleteRemoteBranch
  defdelegate read_branch_file(task, path), to: Actions.ReadBranchFile
  defdelegate read_default_branch_file(project, path), to: Actions.ReadDefaultBranchFile
  defdelegate read_merged_change(project, sha), to: Actions.ReadMergedChange
  defdelegate list_default_branch_files(project, directory), to: Actions.ListDefaultBranchFiles
  defdelegate list_default_branch_paths(project, paths), to: Actions.ListDefaultBranchPaths
  defdelegate list_branch_paths(task, paths), to: Actions.ListBranchPaths
  defdelegate copy_env_files(project), to: Actions.CopyEnvFiles
  defdelegate copy_env_file(project, task), to: Actions.CopyEnvFile

  defdelegate load_diff(scope, task, filter \\ :branch, previous_files \\ []), to: Actions.LoadDiff
  defdelegate load_diff_hunks(scope, task, ranges), to: Actions.LoadDiffHunks
  defdelegate read_diff_image(task, path, side, filter), to: Actions.ReadDiffImage

  defdelegate expand_diff_gap(task, path, gap_index, start_line, end_line, revision \\ :worktree),
    to: Actions.ExpandDiffGap

  defdelegate list_viewed_files(scope, task, document), to: Actions.ListViewedFiles
  defdelegate set_file_viewed(scope, task, document, path, digest, viewed), to: Actions.SetFileViewed
  defdelegate delete_viewed_files(task), to: Actions.DeleteViewedFiles
end
