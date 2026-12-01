defmodule Rail.Pipeline.Utils.UpdatePlanBranch do
  @moduledoc """
  Brings a task's branch up to the default branch before each Plan turn, so a fix merged since the task started
  reaches the turn and the worktree setup beside it. At Plan the branch has no commits of its own, so this is a
  fast-forward; one that has them is left as it is for Update to merge, since Plan writes no code to merge with.
  Nothing here stops the turn: what Rail could not do is said in the conversation.
  """

  import Rail.Pipeline.Utils.StartWorktreeSetup

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  @doc """
  Fast-forwards `run`'s task's branch to `origin/<default branch>` as Rail last fetched it, and says in the run's
  conversation what moved or why nothing did. Returns `:ok`.
  """
  def update_plan_branch(%Run{task: %Task{} = task} = run) do
    %Project{default_branch: base} = project = Repo.get!(Project, task.project_id)

    cond do
      # Only a sandbox's checkout is moved; one on Rail's own disk is left as it was.
      Rail.sandbox_runtime() != :docker ->
        :ok

      not Task.worktree_present?(task) ->
        :ok

      # Files moving under a running setup could break it halfway; the turn after it finishes moves them.
      setup_live?(task) ->
        say(run, "The worktree setup is still running, so the branch stays where it is until the next turn.")

      true ->
        case Git.fast_forward_branch(project, task) do
          {:ok, :up_to_date} ->
            :ok

          {:ok, %{to: to}} ->
            say(run, "Brought the branch up to origin/#{base} (#{short(to)}) before this turn.")

          {:error, :own_commits} ->
            say(
              run,
              "The branch has commits of its own, so Rail left it behind origin/#{base} rather than merge at Plan. Update merges it in once the task is at Review."
            )

          {:error, {:conflicts, paths}} ->
            say(
              run,
              "The branch stays behind origin/#{base}: its uncommitted changes conflict with it in #{Enum.map_join(paths, ", ", &"`#{&1}`")}."
            )

          {:error, reason} ->
            say(run, "Could not bring the branch up to origin/#{base} before this turn: #{describe(reason)}")
        end
    end
  end

  # One line, since a log line that wraps reads its tail as the agent's words.
  defp say(%Run{id: run_id}, text) do
    _logged = Pipeline.append_run_events(run_id, nil, ["[rail] " <> (text |> String.split() |> Enum.join(" "))])
    :ok
  end

  defp short(sha), do: String.slice(sha, 0, 7)

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
