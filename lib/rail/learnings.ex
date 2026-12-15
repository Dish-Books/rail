defmodule Rail.Learnings do
  @moduledoc """
  Public context for the knowledge base: the rules each project learned, the sightings behind them and the proposals that change them.
  Agents never write rules; corrections are sightings for the curator, and only a person's approval or the curator's three-task check makes a rule.
  """

  use Rail.TracingDecorator

  alias Rail.Learnings.Actions

  @decorate_all span()

  defdelegate list_learnings(opts \\ []), to: Actions.ListLearnings
  defdelegate count_learnings(opts \\ []), to: Actions.CountLearnings
  defdelegate get_learning(id), to: Actions.GetLearning
  defdelegate get_learning_stats(learning), to: Actions.GetLearningStats
  defdelegate create_learning(scope, project, attrs), to: Actions.CreateLearning
  defdelegate update_learning(scope, learning, attrs), to: Actions.UpdateLearning
  defdelegate retire_learning(scope, learning), to: Actions.RetireLearning
  defdelegate embed_learning(learning), to: Actions.EmbedLearning
  defdelegate embed_query(query), to: Actions.EmbedQuery
  defdelegate embed_document(text), to: Actions.EmbedDocument
  defdelegate list_learning_proposals(opts \\ []), to: Actions.ListLearningProposals
  defdelegate get_learning_proposal(id), to: Actions.GetLearningProposal
  defdelegate approve_learning_proposal(scope, proposal), to: Actions.ApproveLearningProposal
  defdelegate reject_learning_proposal(scope, proposal), to: Actions.RejectLearningProposal
  defdelegate choose_task_proposal(scope, proposal, choice), to: Actions.ChooseTaskProposal
  defdelegate finalize_task_proposals(task), to: Actions.FinalizeTaskProposals
  defdelegate reject_task_proposals(task), to: Actions.RejectTaskProposals
  defdelegate retrieve_learnings(target, queries), to: Actions.RetrieveLearnings
  defdelegate record_corrections(task, records), to: Actions.RecordCorrections
  defdelegate record_overrides(task, findings), to: Actions.RecordOverrides
  defdelegate delete_task_observations(task), to: Actions.DeleteTaskObservations
  defdelegate match_past_answer(task, question), to: Actions.MatchPastAnswer
  defdelegate handle_issue_finished(issue), to: Actions.HandleIssueFinished
  defdelegate extract_task_learnings(task), to: Actions.ExtractTaskLearnings
  defdelegate build_task_files(task), to: Actions.BuildTaskFiles
  defdelegate save_task_proposal(task, attrs), to: Actions.SaveTaskProposal
  defdelegate save_support_proposals(conversation, line, rules), to: Actions.SaveSupportProposals
  defdelegate curate_learnings(project), to: Actions.CurateLearnings
  defdelegate backfill_learnings(project), to: Actions.BackfillLearnings
end
