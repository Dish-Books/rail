defmodule Rail.Pipeline.Utils.FinishReview do
  @moduledoc """
  Finishes a task's Review: its last pass is marked finished, its pull request leaves draft, and a task at
  Review moves on to Finalize, where a teammate marks it ready for a tech lead.
  """

  import Rail.Pipeline.Utils.MarkPullRequestReady
  import Rail.Pipeline.Utils.WriteReview

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Marks `task`'s last pass finished and its pull request ready. Returns the task as it now stands.
  """
  def finish_review(%Task{} = task) do
    task = Repo.preload(task, :issue)
    [_first | _rest] = passes = Pipeline.read_review(task)
    last = List.last(passes)
    write_review(task, List.replace_at(passes, -1, %{last | finished_at: last.finished_at || DateTime.utc_now()}))
    task = mark_pull_request_ready(task)

    if task.stage == :review do
      {:ok, finalizing} = Pipeline.enter_stage(task, :finalize, start: false)
      finalizing
    else
      task
    end
  end
end
