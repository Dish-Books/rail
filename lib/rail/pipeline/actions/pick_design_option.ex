defmodule Rail.Pipeline.Actions.PickDesignOption do
  @moduledoc """
  Records which of the design options the human chose, and tells the Plan agent, at once when it is idle and with
  the next message sent when it is working.

  The pick is Rail's, not the agent's: it is stamped on the option's row, and the pod reads it as `design/picked`, a
  file the brief tells the agents never to write. Plan hears about it as a message from the human, and its brief says
  what to do with it. The pick also deletes the options not picked, with their pages and screenshots.
  """

  import Ecto.Query

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DesignOption
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Workers.DeleteObjects
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Picks the option `key` from the design `run` produced, telling Plan as the scope's user.

  Returns `{:ok, run}` once the pick is recorded: Plan told, or still working, where the next message carries it.
  """
  def pick_design_option(%Scope{} = scope, %Run{} = run, key) when is_binary(key) do
    run = Repo.preload(run, [task: :runs], force: true)
    task = run.task

    with :ok <- pickable(task),
         {:ok, option, others} <- option(task, key),
         {:ok, told} <- tell(scope, run, option) do
      others = Enum.map(others, & &1.key)

      Repo.transaction(fn ->
        Repo.delete_all(
          from o in DesignOption,
            where: o.task_id == ^task.id and o.project_id == ^task.project_id and o.key in ^others
        )

        Repo.update_all(
          from(o in DesignOption, where: o.task_id == ^task.id and o.project_id == ^task.project_id and o.key == ^key),
          set: [picked_at: DateTime.utc_now()]
        )
      end)

      prefixes = for other <- others, kind <- [:page, :screenshot], do: DesignOption.object_key(task.id, other, kind)
      {:ok, _job} = %{prefixes: prefixes} |> DeleteObjects.new() |> Oban.insert()

      Pipeline.broadcast_output_saved(task)
      {:ok, told}
    end
  end

  defp pickable(%Task{stage: stage}) when stage != :plan, do: {:error, {:invalid_stage, stage}}
  defp pickable(%Task{}), do: :ok

  defp tell(%Scope{} = scope, %Run{} = run, option) do
    if Task.running?(run.task) do
      {:ok, run}
    else
      with {:ok, _delivery, sent} <- Pipeline.send_message(scope, run, "I picked #{option.title} (#{option.key})."),
           do: {:ok, sent}
    end
  end

  defp option(%Task{} = task, key) do
    case Pipeline.read_design(task) do
      %{picked: picked} when is_binary(picked) -> {:error, :already_picked}
      %{options: options} -> options |> Enum.split_with(&(&1.key == key)) |> found()
      nil -> {:error, :design_not_found}
    end
  end

  defp found({[], _others}), do: {:error, :option_not_found}
  defp found({[option | _duplicates], others}), do: {:ok, option, others}
end
