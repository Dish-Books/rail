defmodule Rail.Pipeline.Utils.CuratorFiles do
  @moduledoc false

  import Ecto.Query

  alias Rail.Learnings
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  What `task`'s curator reads in its `learnings` folder, as turn files `%{path:, data:, mode:}`, built afresh from the
  database and GitHub while the task waits at Finalize marked ready with a curator run; `[]` otherwise.
  """
  def curator_files(%Task{stage: :finalize, marked_ready_at: %DateTime{}, merged_at: nil} = task) do
    curated? =
      Repo.exists?(from r in Run, join: role in assoc(r, :role), where: r.task_id == ^task.id and role.stage == :curator)

    files = if curated?, do: [{"proposals.md", proposals_file(task)} | Learnings.build_task_files(task)], else: []

    for {name, data} <- files, do: %{path: Path.join([task.scratch_path, "learnings", name]), data: data, mode: 0o644}
  end

  def curator_files(%Task{}), do: []

  defp proposals_file(%Task{} = task) do
    proposals =
      Learnings.list_learning_proposals(
        task_id: task.id,
        project_id: task.project_id,
        statuses: [:pending, :approved, :rejected],
        targets: true
      )

    entries =
      Enum.map(proposals, fn %LearningProposal{} = proposal ->
        target = Enum.map_join(proposal.targets, "", &"\nReplaces #{&1.id}: #{&1.rule}\n")

        """
        ## #{proposal.id} · #{LearningProposal.action_label(proposal.action)} · #{decision(proposal)}

        #{proposal.title}

        #{proposal.learning.rule}
        #{target}
        """
      end)

    "# Your proposals on this task so far, with how each was decided\n\n" <> Enum.join(entries, "\n")
  end

  defp decision(%LearningProposal{status: :pending, choice: choice}) when choice in [:approved, :rejected],
    do: "#{choice} so far, decided when the task merges"

  defp decision(%LearningProposal{status: status}), do: status
end
