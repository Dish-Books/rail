defmodule Rail.Issues do
  @moduledoc """
  Context boundary for issues, which Rail tracks itself in `Rail.Issues.Tracker`. A write tells the pages showing the
  issue through `Rail.Issues.Workers.SyncIssue`.
  """

  use Rail.PermissionsDecorator
  use Rail.TracingDecorator

  alias Rail.Issues.Actions

  @decorate_all span()

  defdelegate list_issues(opts \\ []), to: Actions.ListIssues
  defdelegate search_issues(project_id, query), to: Actions.SearchIssues
  defdelegate get_cycles(project), to: Actions.GetCycles
  defdelegate get_statuses(scope, project), to: Actions.GetStatuses
  defdelegate get_blockers(issues), to: Actions.GetBlockers
  defdelegate get_cycle_progress(project, cycle), to: Actions.GetCycleProgress
  defdelegate update_cycle(scope, project, cycle_id, attrs), to: Actions.UpdateCycle
  defdelegate set_issue_cycle(scope, issue, cycle_id), to: Actions.SetIssueCycle
  defdelegate set_issue_initiative(scope, issue, initiative_id), to: Actions.SetIssueInitiative
  defdelegate find_cycle(project, wanted), to: Actions.FindCycle
  defdelegate close_cycle_day(today), to: Actions.CloseCycleDay
  defdelegate get_issue(id, opts \\ []), to: Actions.GetIssue
  defdelegate find_issue(scope, identifier, opts \\ []), to: Actions.FindIssue
  defdelegate create_issue(scope, project, attrs), to: Actions.CreateIssue
  defdelegate update_issue(issue, attrs), to: Actions.UpdateIssue
  defdelegate claim_issue(scope, issue), to: Actions.ClaimIssue
  defdelegate link_pull_request(scope, issue), to: Actions.LinkPullRequest
  defdelegate advance_issue_state(issue), to: Actions.AdvanceIssueState
  defdelegate link_url(issue, url, title), to: Actions.LinkUrl
  defdelegate reset_issue_state(issue, state), to: Actions.ResetIssueState
  defdelegate set_issue_status(scope, issue, status), to: Actions.SetIssueStatus
  defdelegate add_testing_scenario(scope, issue, title), to: Actions.AddTestingScenario
  defdelegate save_testing_scenario(scope, issue, scenario_id, attrs), to: Actions.SaveTestingScenario
  defdelegate remove_testing_scenario(scope, issue, scenario_id), to: Actions.RemoveTestingScenario
  defdelegate save_testing_place(scope, issue, attrs), to: Actions.SaveTestingPlace
  defdelegate add_testing_image(scope, issue, scenario_id, filename, data), to: Actions.AddTestingImage
  defdelegate remove_testing_image(scope, issue, scenario_id, url), to: Actions.RemoveTestingImage
  defdelegate mark_issue_tested(scope, issue, attrs), to: Actions.MarkIssueTested
  defdelegate send_issue_to_triage(scope, issue), to: Actions.SendIssueToTriage
  defdelegate request_test_scenarios(issue, merge_sha), to: Actions.RequestTestScenarios
  defdelegate write_test_scenarios(issue, merge_sha), to: Actions.WriteTestScenarios
  defdelegate edit_issue(scope, issue, attrs), to: Actions.EditIssue
  defdelegate send_issue_chat(scope, issue, attrs, images \\ []), to: Actions.SendIssueChat
  defdelegate run_issue_chat(issue), to: Actions.RunIssueChat
  defdelegate upload_file(scope, issue, filename, data), to: Actions.UploadFile
  defdelegate block_issue(scope, blocker, blocked), to: Actions.BlockIssue
  defdelegate unblock_issue(scope, blocker, blocked), to: Actions.UnblockIssue
  defdelegate assign_issue(scope, issue, owner_user_id), to: Actions.AssignIssue
  defdelegate set_blockers(scope, issue, blockers), to: Actions.SetBlockers
  defdelegate change_issue(scope, issue, attrs), to: Actions.ChangeIssue

  defdelegate get_project_issue(project, identifier), to: Actions.GetProjectIssue
  defdelegate upload_asset(issue, filename, content_type, data_binary), to: Actions.UploadAsset
  defdelegate get_asset(issue, path), to: Actions.GetAsset
  defdelegate asset_key(issue, name), to: Actions.AssetKey
  defdelegate comment(scope, issue, attrs), to: Actions.Comment
  defdelegate handle_github_webhook(project, event, payload), to: Actions.HandleGithubWebhook
end
