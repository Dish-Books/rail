defmodule Rail.Pipeline.Utils.PrepareTurn do
  @moduledoc """
  Readies a task's checkout for an engineer's turn: the default branch fetched from `origin`, for a round that
  merges it in, and the task's own branch checked against what was pushed to it. Nothing failing stops the turn: it
  is said in the conversation instead.
  """

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  @doc """
  Fetches the default branch and checks the branch against `origin` for `run`'s next turn. Returns what the turn's
  prompt opens with: a line for each thing the branch must merge in before Rail can push it, or `""`.
  """
  def prepare_turn(%Run{task: %Task{} = task} = run) do
    %Project{default_branch: base} = project = Repo.get!(Project, task.project_id)

    if Task.checkout_present?(task) do
      with {:error, reason} <- Git.fetch_default_branch(project, task) do
        say(
          run,
          "Could not fetch origin/#{base} before this turn, so the copy fetched last is what the branch is checked against: #{describe(reason)}"
        )
      end

      pushed(task)
    else
      ""
    end
  end

  # Rail never pushes over the remote branch, so what was pushed to it that the branch lacks is merged in first,
  # rather than found when Rail goes to push at the end of the turn.
  defp pushed(%Task{branch_name: branch} = task) do
    case Git.check_push(task) do
      :ok ->
        ""

      {:error, :pushed_outside_rail} ->
        "Someone pushed to origin/#{branch} outside Rail, and the branch does not have those commits: merge " <>
          "origin/#{branch} in before anything else, so Rail can push the branch when this turn ends.\n\n"

      {:error, :history_rewritten} ->
        "The branch has rewritten commits already pushed to origin/#{branch}, which Rail never pushes over: " <>
          "merge origin/#{branch} in before anything else, so Rail can push the branch when this turn ends.\n\n"
    end
  end

  # One line, since a log line that wraps reads its tail as the agent's words.
  defp say(%Run{id: run_id}, text) do
    _logged = Pipeline.append_run_events(run_id, nil, ["[rail] " <> (text |> String.split() |> Enum.join(" "))])
    :ok
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
