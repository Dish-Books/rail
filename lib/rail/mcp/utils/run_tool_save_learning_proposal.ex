defmodule Rail.Mcp.Utils.RunToolSaveLearningProposal do
  @moduledoc """
  Saves a rule change the curator proposes from a task, or revises one of its own still pending.
  """

  import Rail.Learnings.Utils.ListPromotions

  alias Rail.Learnings
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Pipeline.Schemas.Task

  @fields [:action, :proposal, :target, :title, :summary, :rule, :why, :kind, :path_glob, :promote_to]

  @doc "Saves the proposal `arguments` describe for `task`, or says why it was refused."
  def run_tool_save_learning_proposal(%Task{} = task, arguments, _opts) do
    attrs =
      @fields
      |> Map.new(fn key ->
        value = arguments[Atom.to_string(key)]
        {key, if(is_binary(value), do: value)}
      end)
      |> Map.put(:roles, strings(arguments["roles"]))
      |> Map.put(:evidence, strings(arguments["evidence"]))

    case Learnings.save_task_proposal(task, attrs) do
      {:ok, %LearningProposal{id: id}} ->
        {:ok, "Saved as #{id}. Save again with this id to change it."}

      {:error, :already_decided} ->
        {:refused, "Nothing saved: a person already decided that proposal, so it can no longer change."}

      {:error, :not_found} ->
        {:refused, "Nothing saved: no active rule, or proposal of this task's, has that id."}

      {:error, :bad_action} ->
        {:refused,
         "Nothing saved: `action` is add, rewrite, retire, or promote with `promote_to`, or pass `proposal` to change one."}

      {:error, :unchanged} ->
        {:refused,
         "Nothing saved: a rewrite must change the rule's wording. To move a rule somewhere it is enforced, use promote."}

      {:error, {:promotion_underway, promotion}} ->
        {:refused, "Nothing saved: that rule is already being promoted. #{describe_promotion(promotion)}"}

      {:error, %Ecto.Changeset{}} = invalid ->
        invalid
    end
  end

  defp strings(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp strings(_missing), do: nil
end
