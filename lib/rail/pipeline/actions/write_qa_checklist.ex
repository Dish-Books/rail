defmodule Rail.Pipeline.Actions.WriteQaChecklist do
  @moduledoc """
  Saves the checklist a QA pass is working to for its task and platform.

  The whole list every time, because it is a statement of the pass rather than a
  journal of it: the rows are written before anything is driven and each one
  carries whatever it has come to since. `Rail.Pipeline.record_qa_check/4` marks a
  row off by handing the list back through here.

  A second call replaces the list, so a pass that re-plans mid-way says so rather
  than leaving a row nobody will reach. One thing survives it: a row whose key
  was already on the list and had been run keeps its outcome, marked as carried.

  That is what makes a second QA pass affordable. The pass lists every check
  again, re-runs the ones the new commits could have touched, and the rest stand
  as they were answered rather than being driven a second time for no reason.
  """

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.QaCheck
  alias Rail.Pipeline.Schemas.QaChecklist
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Records `checks` as `task`'s checklist for `platform`, web's by default, and returns it, or the changeset that
  refused it.
  """
  def write_qa_checklist(%Task{} = task, checks, platform \\ nil) when is_list(checks) do
    changeset = QaChecklist.changeset(%QaChecklist{}, %{checks: checks})

    with {:ok, %QaChecklist{} = checklist} <- Ecto.Changeset.apply_action(changeset, :insert) do
      checks = Enum.map(checklist.checks, &carry(&1, answered(task, platform)))

      {:ok, saved} =
        Repo.insert(
          %{checklist | project_id: task.project_id, task_id: task.id, platform: platform || :web, checks: checks},
          on_conflict: {:replace, [:checks, :updated_at]},
          conflict_target: [:task_id, :platform],
          returning: true
        )

      Pipeline.broadcast_output_saved(task)

      {:ok, saved}
    end
  end

  defp answered(%Task{} = task, platform) do
    case Pipeline.read_qa_checklist(task, platform) do
      {:ok, %QaChecklist{checks: checks}} -> Map.new(checks, &{&1.key, &1})
      {:error, :qa_checklist_not_found} -> %{}
    end
  end

  defp carry(%QaCheck{outcome: :pending} = check, answered) do
    case answered[check.key] do
      %QaCheck{outcome: :pending} -> check
      %QaCheck{} = ran -> %{check | outcome: ran.outcome, note: ran.note, carried: true}
      nil -> check
    end
  end

  defp carry(%QaCheck{} = check, _answered), do: check
end
