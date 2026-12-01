defmodule Rail.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox
  alias Rail.Pipeline.Schemas.Task

  using do
    quote do
      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Mimic
      import Rail.DataCase
      import Rail.Scope, only: [user_scope: 0, user_scope: 1, temp_user_scope: 0, temp_user_scope: 1, system_scope: 0]
      import RailTest.Helpers
      import RailTest.HostHelpers
      import RailTest.McpHelpers
      import RailTest.RunnerHelpers

      alias Rail.Repo

      setup :verify_on_exit!
      setup {RailTest.OwnBroadcasts, :own}
      setup :stub_agent_spawn
      setup :stub_git_repo_check
      setup :stub_worktree_slot
      setup :stub_worktree_databases
      setup :stub_prepare_turn
      setup :stub_update_plan_branch
    end
  end

  setup_all tags do
    if tags[:shared_sandbox] do
      pid = Sandbox.start_owner!(Rail.Repo, shared: false)
      Sandbox.allow(Rail.Repo, pid, self())
      ExUnit.Callbacks.on_exit(fn -> Sandbox.stop_owner(pid) end)
      %{sandbox_owner: pid}
    else
      :ok
    end
  end

  # The projects lib/test_helper.exs seeds, for any test that needs one but not a particular one.
  setup tags do
    Rail.DataCase.setup_sandbox(tags)

    %{
      project: :persistent_term.get({RailTest, :project}),
      github_project: :persistent_term.get({RailTest, :github_project})
    }
  end

  @doc """
  Keeps every test off the real agent CLIs.

  Dispatch is on in test, the same as anywhere else, so what stops a test
  spawning `claude` is this: the spawn boundary answers with a pretend pid. A
  test that is about spawning overrides it with its own `expect/3`, or tags
  itself `@moduletag :real_spawn` to run a real child.

  A pretend pid has nothing to follow, so no Follower is started for it either.
  One would outlive the test with no sandbox to read from, and enough of those
  crashing takes `Rail.Tools.FollowerSupervisor` down under every other test.
  """
  def stub_agent_spawn(%{real_spawn: true}), do: :ok

  def stub_agent_spawn(_context) do
    Mimic.stub(Rail.Tools, :spawn_os_process, fn _executable, _args, _opts ->
      {:ok, nil, System.unique_integer([:positive])}
    end)

    Mimic.stub(Rail.Tools.FollowerSupervisor, :start_follower, fn _os_process, _opts -> {:ok, self()} end)

    Mimic.stub(Rail.Tools, :os_process_alive?, fn _os_pid -> false end)
    Mimic.stub(Rail.Tools, :terminate_os_process, fn _os_pid, _opts -> :ok end)

    :ok
  end

  @doc """
  Lets a project be saved with any `clone_path`.

  A project's checkout is only read when a worktree is made from it, so a test
  that never makes one has no reason to put a repository on disk. A test about
  the check overrides it with its own `expect/3`.
  """
  def stub_git_repo_check(_context) do
    Mimic.stub(Rail.Git, :git_repo?, fn _path -> true end)

    :ok
  end

  @doc """
  Gives a task with no worktree slot one no other test holds, whenever it claims one.

  Slots are unique across tasks and a test's claim is uncommitted until it ends, so two
  tests claiming the lowest free slot wait on each other. `@tag :real_worktree_slot` opts out.
  """
  def stub_worktree_slot(%{real_worktree_slot: true}), do: :ok

  def stub_worktree_slot(_context) do
    # Named once, since a util is imported rather than aliased and Mimic needs the module.
    module = Rail.Pipeline.Utils.ClaimWorktreeSlot

    Mimic.stub(module, :claim_worktree_slot, fn
      %Task{worktree_slot: nil} = task ->
        task = task |> Task.changeset(%{worktree_slot: 1_000 + System.unique_integer([:positive])}) |> Rail.Repo.update!()
        {:ok, task}

      %Task{} = task ->
        Mimic.call_original(module, :claim_worktree_slot, [task])
    end)

    :ok
  end

  @doc """
  Keeps every test's cleanup off the databases on the test Postgres.

  A worktree's databases are dropped by name from its slot, and a test's slot can be any number, so a real drop
  could take a developer's own worktree databases. `@tag :real_worktree_databases` opts out.
  """
  def stub_worktree_databases(%{real_worktree_databases: true}), do: :ok

  def stub_worktree_databases(_context) do
    Mimic.stub(Rail.Pipeline.Utils.DropWorktreeDatabases, :drop_worktree_databases, fn %Task{} -> [] end)

    :ok
  end

  @doc """
  Keeps every agent turn off the network: readying a turn fetches the default branch with a token minted
  from GitHub. `@tag :real_prepare_turn` opts out.
  """
  def stub_prepare_turn(%{real_prepare_turn: true}), do: :ok

  def stub_prepare_turn(_context) do
    Mimic.stub(Rail.Pipeline.Utils.PrepareTurn, :prepare_turn, fn _run -> "" end)

    :ok
  end

  @doc """
  Keeps every Plan turn off git: most tests' worktree is a plain directory, where bringing the branch up to the default
  branch would only say it could not. `@tag :real_update_plan_branch` opts out.
  """
  def stub_update_plan_branch(%{real_update_plan_branch: true}), do: :ok

  def stub_update_plan_branch(_context) do
    Mimic.stub(Rail.Pipeline.Utils.UpdatePlanBranch, :update_plan_branch, fn _run -> :ok end)

    :ok
  end

  def setup_sandbox(tags) do
    if is_pid(tags[:sandbox_owner]) do
      Sandbox.allow(Rail.Repo, tags[:sandbox_owner], self())
    else
      shared? = not Map.get(tags, :async, false)
      pid = Sandbox.start_owner!(Rail.Repo, shared: shared?)
      ExUnit.Callbacks.on_exit(fn -> Sandbox.stop_owner(pid) end)
    end

    :ok
  end

  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _match, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
