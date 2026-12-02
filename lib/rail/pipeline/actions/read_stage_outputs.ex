defmodule Rail.Pipeline.Actions.ReadStageOutputs do
  @moduledoc """
  Reads the outputs a task's custom stages saved, which every later stage is given.
  """

  import Ecto.Query

  alias Rail.Issues.Schemas.IssueStage
  alias Rail.Pipeline.Schemas.StageOutput
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Returns each output saved so far as `%{name:, position:, markdown:, saved_at:}`, in the order the issue's sequence
  runs them, leaving out one saved under a name its position no longer has.
  """
  def read_stage_outputs(%Task{} = task) do
    task = Repo.preload(task, :issue)

    saved =
      from(o in StageOutput,
        where: o.task_id == ^task.id and o.project_id == ^task.project_id,
        select: {{o.position, o.name}, o}
      )
      |> Repo.all()
      |> Map.new()

    for {%IssueStage{stage: :custom, name: name}, index} <- Enum.with_index(task.issue.stages, 1),
        %StageOutput{} = output <- [saved[{index, name}]] do
      %{name: name, position: index, markdown: output.markdown, saved_at: output.updated_at}
    end
  end
end
