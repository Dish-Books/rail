defmodule Rail.Support do
  @moduledoc """
  Public context for support: Intercom conversations mirrored into Rail, and the agent's
  draft reply and forward list a support person sends from the Support tab.
  """

  use Rail.PermissionsDecorator
  use Rail.TracingDecorator

  alias Rail.Support.Actions

  @decorate_all span()

  defdelegate list_intercom_workspaces(opts \\ []), to: Actions.ListIntercomWorkspaces
  defdelegate get_intercom_workspace(by), to: Actions.GetIntercomWorkspace

  @decorate can?(resource: :intercom_workspace, action: :create)
  defdelegate create_intercom_workspace(scope, project, attrs), to: Actions.CreateIntercomWorkspace

  @decorate can?(resource: :intercom_workspace, action: :update)
  defdelegate update_intercom_workspace(scope, workspace, attrs), to: Actions.UpdateIntercomWorkspace

  defdelegate handle_intercom_webhook(workspace, payload), to: Actions.HandleIntercomWebhook
  defdelegate backfill_intercom_workspace(workspace, starting_after), to: Actions.BackfillIntercomWorkspace
  defdelegate sync_intercom_conversation(workspace, external_id, opts \\ []), to: Actions.SyncIntercomConversation
  defdelegate list_support_conversations(opts \\ []), to: Actions.ListSupportConversations
  defdelegate count_support_conversations(opts), to: Actions.CountSupportConversations
  defdelegate get_support_conversation(scope, id), to: Actions.GetSupportConversation
  defdelegate run_support_agent(conversation), to: Actions.RunSupportAgent
  defdelegate recover_support_drafts(), to: Actions.RecoverSupportDrafts
  defdelegate draft_support_reply(scope, conversation), to: Actions.DraftSupportReply
  defdelegate send_support_chat(scope, conversation, attrs, images \\ []), to: Actions.SendSupportChat
  defdelegate decide_support_rule(scope, conversation, proposal_id, choice), to: Actions.DecideSupportRule
  defdelegate update_support_draft(scope, conversation, attrs), to: Actions.UpdateSupportDraft
  defdelegate mark_support_done(scope, conversation), to: Actions.MarkSupportDone
  defdelegate send_support_reply(scope, conversation), to: Actions.SendSupportReply
  defdelegate send_support_message(scope, conversation, text), to: Actions.SendSupportMessage
  defdelegate handle_issue_finished(issue), to: Actions.HandleIssueFinished
end
