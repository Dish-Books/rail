defmodule RailWeb.CoreComponents do
  @moduledoc """
  Every shared function component, in one import.

  `RailWeb.html_helpers/0` imports this, so a LiveView, LiveComponent or function
  component can render any of them without an import of its own. It must not
  `use RailWeb, :html` itself, or it would import itself.
  """

  alias RailWeb.Components

  defdelegate activity_feed(assigns), to: Components.ActivityFeed
  defdelegate agent_chat(assigns), to: Components.AgentChat
  defdelegate answer_field(assigns), to: Components.AnswerField
  defdelegate answers_card(assigns), to: Components.AnswersCard
  defdelegate as_of_bar(assigns), to: Components.AsOfBar
  defdelegate assignee(assigns), to: Components.IssueIcons
  defdelegate browser_picker(assigns), to: Components.BrowserPicker
  defdelegate button(assigns), to: Components.Button
  defdelegate changed_comments(assigns), to: Components.ChangedComments
  defdelegate child_switcher(assigns), to: Components.ChildSwitcher
  defdelegate cited_rules(assigns), to: Components.CitedRules
  defdelegate comment_body(assigns), to: Components.CommentEdit
  defdelegate comment_box(assigns), to: Components.CommentBox
  defdelegate comment_edit_button(assigns), to: Components.CommentEdit
  defdelegate comment_images(assigns), to: Components.CommentImages
  defdelegate comment_list(assigns), to: Components.CommentList
  defdelegate commentable_line(assigns), to: Components.CommentableLine
  defdelegate commit_picker(assigns), to: Components.CommitPicker
  defdelegate cycle_chart(assigns), to: Components.CycleChart
  defdelegate cycle_dates_modal(assigns), to: Components.CycleDatesModal
  defdelegate cycle_panel(assigns), to: Components.CyclePanel
  defdelegate design_comment_control(assigns), to: Components.DesignCommentControl
  defdelegate diff_comment(assigns), to: Components.DiffComment
  defdelegate diff_comment_list(assigns), to: Components.DiffCommentList
  defdelegate diff_hunk(assigns), to: Components.DiffHunk
  defdelegate diff_pane(assigns), to: Components.DiffPane
  defdelegate diff_row(assigns), to: Components.DiffRow
  defdelegate diff_stat(assigns), to: Components.DiffStat
  defdelegate due_label(assigns), to: Components.DueLabel
  defdelegate demo_player(assigns), to: Components.DemoPlayer
  defdelegate discard_dialog(assigns), to: Components.DiscardDialog
  defdelegate coderabbit_dialog(assigns), to: Components.CoderabbitDialog
  defdelegate dispatch_banner(assigns), to: Components.DispatchBanner
  defdelegate document_changes(assigns), to: Components.DocumentChanges
  defdelegate document_comment(assigns), to: Components.DocumentComment
  defdelegate element_preview(assigns), to: Components.ElementPreview
  defdelegate env_file_table(assigns), to: Components.EnvFileTable
  defdelegate finding_code(assigns), to: Components.FindingCode
  defdelegate finding_detail(assigns), to: Components.FindingDetail
  defdelegate finding_issue(assigns), to: Components.FindingIssue
  defdelegate finding_list(assigns), to: Components.FindingList
  defdelegate fix_plan_sheet(assigns), to: Components.FixPlanSheet
  defdelegate icon(assigns), to: Components.Icon
  defdelegate image_chip(assigns), to: Components.ImageChip
  defdelegate image_view(assigns), to: Components.ImageView
  defdelegate in_progress_tasks(assigns), to: Components.InProgressTasks
  defdelegate input(assigns), to: Components.Input
  defdelegate issue_card(assigns), to: Components.IssueCard
  defdelegate issue_relation_list(assigns), to: Components.IssueRelationList
  defdelegate issue_origin(assigns), to: Components.IssueOrigin
  defdelegate issue_view(assigns), to: Components.IssueView
  defdelegate learning_detail(assigns), to: Components.LearningDetail
  defdelegate learning_form_modal(assigns), to: Components.LearningFormModal
  defdelegate learning_kind(assigns), to: Components.LearningKind
  defdelegate learning_proposal_detail(assigns), to: Components.LearningProposalDetail
  defdelegate learning_status(assigns), to: Components.LearningStatus
  defdelegate learnings_queue(assigns), to: Components.LearningsQueue
  defdelegate local_time(assigns), to: Components.LocalTime
  defdelegate markdown(assigns), to: Components.Markdown
  defdelegate nav(assigns), to: Components.Nav
  defdelegate overview_stats(assigns), to: Components.OverviewStats
  defdelegate plan_comment_card(assigns), to: Components.PlanCommentCard
  defdelegate plan_comment_tray(assigns), to: Components.PlanCommentTray
  defdelegate plan_cards(assigns), to: Components.PlanCards
  defdelegate plan_sheet(assigns), to: Components.PlanSheet
  defdelegate priority_icon(assigns), to: Components.IssueIcons
  defdelegate progress_bar(assigns), to: Components.ProgressBar
  defdelegate project_badge(assigns), to: Components.ProjectBadge
  defdelegate remove_scenario_dialog(assigns), to: Components.RemoveScenarioDialog
  defdelegate review_comment_tray(assigns), to: Components.ReviewCommentTray
  defdelegate review_items(assigns), to: Components.ReviewItems
  defdelegate task_learnings(assigns), to: Components.TaskLearnings
  defdelegate plan_queue(assigns), to: Components.PlanQueue
  defdelegate review_queue(assigns), to: Components.ReviewQueue
  defdelegate round_plan(assigns), to: Components.RoundPlan
  defdelegate review_send_card(assigns), to: Components.ReviewSendCard
  defdelegate review_status(assigns), to: Components.ReviewStatus
  defdelegate reviewed_toggle(assigns), to: Components.ReviewedToggle

  defdelegate screen_comment(assigns), to: Components.ScreenComment
  defdelegate screen_grid(assigns), to: Components.ScreenGrid
  defdelegate task_platforms(assigns), to: Components.TaskPlatforms
  defdelegate qa_verdicts(assigns), to: Components.QaVerdicts
  defdelegate demo_platforms(assigns), to: Components.DemoPlatforms
  defdelegate screen_view(assigns), to: Components.ScreenView
  defdelegate segmented_control(assigns), to: Components.SegmentedControl
  defdelegate settings_nav(assigns), to: Components.SettingsNav
  defdelegate side_sheet(assigns), to: Components.SideSheet
  defdelegate split_board(assigns), to: Components.SplitBoard
  defdelegate stage_sequence(assigns), to: Components.StageSequence
  defdelegate status_icon(assigns), to: Components.IssueIcons
  defdelegate task_layout(assigns), to: Components.TaskLayout
  defdelegate tested_reason_dialog(assigns), to: Components.TestedReasonDialog
  defdelegate testing_badge(assigns), to: Components.TestingBadge
  defdelegate testing_place(assigns), to: Components.TestingPlace
  defdelegate testing_queue(assigns), to: Components.TestingQueue
  defdelegate testing_scenario(assigns), to: Components.TestingScenario
  defdelegate throughput_chart(assigns), to: Components.ThroughputChart
  defdelegate top_app_bar(assigns), to: Components.Nav
  defdelegate support_conversation(assigns), to: Components.SupportConversation
  defdelegate support_draft(assigns), to: Components.SupportDraft
  defdelegate support_message(assigns), to: Components.SupportMessage
  defdelegate support_rule(assigns), to: Components.SupportRule
  defdelegate support_queue(assigns), to: Components.SupportQueue
  defdelegate triage_image(assigns), to: Components.TriageImage
  defdelegate triage_image_view(assigns), to: Components.TriageImageView
  defdelegate triage_queue(assigns), to: Components.TriageQueue
  defdelegate triage_channel_list(assigns), to: Components.TriageChannelList
  defdelegate triage_reply(assigns), to: Components.TriageReply
  defdelegate triage_send_bar(assigns), to: Components.TriageSendBar
  defdelegate triage_thread(assigns), to: Components.TriageThread
  defdelegate triage_ticket(assigns), to: Components.TriageTicket
  defdelegate triage_verdict(assigns), to: Components.TriageVerdict
  defdelegate up_next(assigns), to: Components.UpNext
  defdelegate working_run(assigns), to: Components.WorkingRun
end
