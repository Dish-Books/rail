defmodule Rail.Pipeline do
  @moduledoc """
  Context boundary for the Rail development pipeline.

  A task is created at `:plan`, where one agent writes the plan on the task's first
  round: a ticket, at least three design options when the change has a screen, and one
  implementation plan. The human picks an option, and one approval publishes the
  ticket and the picked design and marks the round approved. Engineer
  builds it and commits it, keeping the branch up to date with the default branch
  itself; Rail pushes the commits a turn leaves and, once CI passes, sends them to Review.

  Review is one run led by a Review lead, with the code reviewer, QA explorers, an
  engineer and a demo recorder as its subagents. A round reads the code and drives
  the running application, the demo is recorded beside it, and the findings land in
  one list for the human to rule on. The Review tray's Send has the engineer fix
  what was ruled Fix, and act on the sender's finding, diff and screen comments, inside
  Review and commit it, and the next round starts once CI passes on
  what the turn committed. A task never goes back to Engineer, and it waits at
  Review, ready to merge, once nothing is left to rule or fix.

  A workflow's file can add custom stages before Plan, Engineer or Review. Each is one agent with the file's prompt
  that saves one markdown file, waits on a person's Approve like Plan, and hands the file to every later stage.

  A task split before splitting was retired waits at Split, its children each an issue and a task of their own,
  until the last child merges.

  A finished review moves the task on to Finalize, which has no run of its own: a teammate marks it ready
  for a tech lead, which starts the project's curator on it, a tech lead's Approve approves its pull request on
  GitHub as that lead, and a tech lead's Merge squash-merges it and enters Merged. Both wait until the curator's
  proposals for the task are decided.
  """

  use Rail.PermissionsDecorator
  use Rail.TracingDecorator

  alias Rail.Pipeline.Actions

  @decorate_all span(except: [:append_run_events, :parse_transcript, :build_prompt, :split_message_images])

  defdelegate run_finished(os_process, outcome \\ %{}, opts \\ []), to: Actions.RunFinished

  defdelegate enter_stage(task, stage, opts \\ []), to: Actions.EnterStage

  defdelegate start_plan_run(scope, issue), to: Actions.StartPlanRun
  defdelegate start_plan_run(run), to: Actions.StartPlanRun
  @decorate can?(resource: :tasks, action: :approve)
  defdelegate approve_plan(scope, run), to: Actions.ApprovePlan

  defdelegate send_plan_to_lead(scope, run), to: Actions.SendPlanToLead
  defdelegate start_plan(scope, run), to: Actions.StartPlan
  defdelegate read_design(task), to: Actions.ReadDesign
  defdelegate get_design_page(task, key), to: Actions.GetDesignPage
  defdelegate save_design_option(task, attrs), to: Actions.SaveDesignOption
  defdelegate pick_design_option(scope, run, key), to: Actions.PickDesignOption
  defdelegate read_plan(task), to: Actions.ReadPlan
  defdelegate save_plan(task, attrs), to: Actions.SavePlan
  defdelegate handle_issue_finished(issue), to: Actions.HandleIssueFinished
  defdelegate share_owner_with_children(issue), to: Actions.ShareOwnerWithChildren

  defdelegate start_engineer_run(run), to: Actions.StartEngineerRun
  defdelegate add_task_platform(scope, task, platform), to: Actions.AddTaskPlatform
  defdelegate run_platform_check(task, os_process, platform, command), to: Actions.RunPlatformCheck
  defdelegate ensure_platform_setup(task, os_process), to: Actions.EnsurePlatformSetup
  defdelegate hand_over_work(scope, run), to: Actions.HandOverWork
  defdelegate send_to_next_stage(run), to: Actions.SendToNextStage
  defdelegate run_ci(scope, run), to: Actions.RunCi
  defdelegate get_ci_status(run), to: Actions.GetCiStatus

  defdelegate start_custom_stage_run(run), to: Actions.StartCustomStageRun
  defdelegate save_stage_output(task, attrs), to: Actions.SaveStageOutput
  defdelegate read_stage_outputs(task), to: Actions.ReadStageOutputs
  defdelegate approve_stage_output(scope, run), to: Actions.ApproveStageOutput

  defdelegate start_review_run(run), to: Actions.StartReviewRun
  defdelegate start_check_run(run), to: Actions.StartCheckRun
  defdelegate save_report(task, role, report, platform \\ nil), to: Actions.SaveReport
  defdelegate read_reports(task), to: Actions.ReadReports
  defdelegate save_finding(task, attrs), to: Actions.SaveFinding
  defdelegate list_findings(task), to: Actions.ListFindings
  defdelegate decide_finding(scope, finding, decision, opts \\ []), to: Actions.DecideFinding
  defdelegate file_finding_issues(scope, task, findings), to: Actions.FileFindingIssues
  defdelegate save_review(task), to: Actions.SaveReview
  defdelegate read_review(task), to: Actions.ReadReview
  defdelegate read_fix_plan(task), to: Actions.ReadFixPlan
  defdelegate save_fix_plan(task, attrs), to: Actions.SaveFixPlan
  defdelegate approve_fix_plan(scope, run, version), to: Actions.ApproveFixPlan
  defdelegate start_fix_round(scope, run), to: Actions.StartFixRound

  defdelegate create_round(task), to: Actions.CreateRound
  defdelegate list_rounds(task), to: Actions.ListRounds
  defdelegate save_round_plan(round, attrs), to: Actions.SaveRoundPlan

  defdelegate mark_ready(scope, task), to: Actions.MarkReady
  defdelegate check_mark_ready(task), to: Actions.CheckMarkReady
  defdelegate check_fix_plan_start(scope, task, findings), to: Actions.CheckFixPlanStart
  defdelegate start_curator(task), to: Actions.StartCurator
  defdelegate start_curator_run(run, opts \\ []), to: Actions.StartCuratorRun
  defdelegate check_learnings(task), to: Actions.CheckLearnings

  @decorate can?(resource: :tasks, action: :merge)
  defdelegate merge_task(scope, task), to: Actions.MergeTask

  @decorate can?(resource: :tasks, action: :approve)
  defdelegate approve_task(scope, task), to: Actions.ApproveTask

  defdelegate list_approvals(task), to: Actions.ListApprovals

  defdelegate request_coderabbit_review(scope, task), to: Actions.RequestCoderabbitReview
  defdelegate handle_coderabbit_check(project, payload), to: Actions.HandleCoderabbitCheck
  defdelegate time_out_coderabbit_review(review_id), to: Actions.TimeOutCoderabbitReview
  defdelegate list_coderabbit_reviews(task), to: Actions.ListCoderabbitReviews

  defdelegate write_qa_checklist(task, checks, platform \\ nil), to: Actions.WriteQaChecklist
  defdelegate read_qa_checklist(task, platform \\ nil), to: Actions.ReadQaChecklist
  defdelegate record_qa_check(task, key, outcome, note \\ nil, platform \\ nil), to: Actions.RecordQaCheck
  defdelegate get_finding_evidence(task, key, index), to: Actions.GetFindingEvidence
  defdelegate get_attachment(task, name), to: Actions.GetAttachment

  defdelegate read_demo(task, platform \\ nil), to: Actions.ReadDemo
  defdelegate get_demo(task, platform \\ nil), to: Actions.GetDemo
  defdelegate start_demo_take(task, platform, started_at \\ nil), to: Actions.StartDemoTake
  defdelegate save_demo_beat(task, platform, attrs), to: Actions.SaveDemoBeat
  defdelegate save_demo_cut(task, platform, at_ms), to: Actions.SaveDemoCut

  defdelegate save_demo(task, attrs, os_process \\ nil), to: Actions.SaveDemo
  defdelegate list_demo_beats(task, platform \\ nil), to: Actions.ListDemoBeats
  defdelegate record_demo(scope, task, platform \\ nil), to: Actions.RecordDemo
  defdelegate check_base(task), to: Actions.CheckBase
  defdelegate update_branch(scope, task), to: Actions.UpdateBranch
  defdelegate retry_run(scope, run), to: Actions.RetryRun
  defdelegate save_screen(task, attrs), to: Actions.SaveScreen
  defdelegate carry_screen(task, key, platform \\ nil), to: Actions.CarryScreen
  defdelegate list_screens(task, opts \\ []), to: Actions.ListScreens
  defdelegate save_qa_shot(task, file, picture), to: Actions.SaveQaShot

  defdelegate start_task(scope, issue), to: Actions.StartTask
  defdelegate adopt_pull_request(scope, issue), to: Actions.AdoptPullRequest
  defdelegate create_task(issue, stage), to: Actions.CreateTask
  defdelegate list_tasks(opts \\ []), to: Actions.ListTasks
  defdelegate update_task(task, attrs), to: Actions.UpdateTask
  defdelegate get_task(id), to: Actions.GetTask
  defdelegate cleanup_task(task), to: Actions.CleanupTask
  defdelegate purge_task(task), to: Actions.PurgeTask
  defdelegate discard_task(scope, task), to: Actions.DiscardTask
  defdelegate return_to_plan(scope, task), to: Actions.ReturnToPlan

  defdelegate ask_questions(run, questions), to: Actions.AskQuestions
  defdelegate answer_question(scope, question, answer, opts \\ []), to: Actions.AnswerQuestion
  defdelegate send_answers(scope, run), to: Actions.SendAnswers
  defdelegate dismiss_round(run), to: Actions.DismissRound
  defdelegate dismiss_question(question), to: Actions.DismissQuestion
  defdelegate get_question(id), to: Actions.GetQuestion
  defdelegate list_questions(task, opts \\ []), to: Actions.ListQuestions

  defdelegate send_message(scope, run, text, opts \\ []), to: Actions.SendMessage
  defdelegate split_message_images(text), to: Actions.SplitMessageImages
  defdelegate create_diff_comment(scope, task, attrs, images \\ []), to: Actions.CreateDiffComment
  defdelegate list_diff_comments(scope, task, opts \\ []), to: Actions.ListDiffComments
  defdelegate delete_diff_comment(scope, comment), to: Actions.DeleteDiffComment
  defdelegate update_diff_comment(scope, comment, attrs), to: Actions.UpdateDiffComment
  defdelegate set_diff_comment_resolved(scope, comment, resolved?), to: Actions.SetDiffCommentResolved
  defdelegate create_screen_comment(scope, task, attrs, images \\ []), to: Actions.CreateScreenComment
  defdelegate list_screen_comments(scope, task, opts \\ []), to: Actions.ListScreenComments
  defdelegate delete_screen_comment(scope, comment), to: Actions.DeleteScreenComment
  defdelegate update_screen_comment(scope, comment, attrs), to: Actions.UpdateScreenComment
  defdelegate create_finding_comment(scope, task, attrs, images \\ []), to: Actions.CreateFindingComment
  defdelegate list_finding_comments(scope, task, opts \\ []), to: Actions.ListFindingComments
  defdelegate delete_finding_comment(scope, comment), to: Actions.DeleteFindingComment
  defdelegate update_finding_comment(scope, comment, attrs), to: Actions.UpdateFindingComment
  defdelegate create_plan_comment(scope, run, attrs, images \\ []), to: Actions.CreatePlanComment
  defdelegate list_plan_comments(scope, task, opts \\ []), to: Actions.ListPlanComments
  defdelegate delete_plan_comment(scope, comment), to: Actions.DeletePlanComment
  defdelegate update_plan_comment(scope, comment, attrs), to: Actions.UpdatePlanComment
  defdelegate list_comments(scope, task), to: Actions.ListComments
  defdelegate read_comment_versions(scope, comment), to: Actions.ReadCommentVersions
  defdelegate send_plan_comments(scope, run), to: Actions.SendPlanComments
  defdelegate stop_and_send_message(scope, run, opts \\ []), to: Actions.StopAndSendMessage
  defdelegate stop_run(scope, run, opts \\ []), to: Actions.StopRun

  defdelegate start_or_resume_run(task, role, checkout_path, opts \\ []), to: Actions.StartOrResumeRun
  defdelegate create_run(attrs), to: Actions.CreateRun
  defdelegate get_run(id), to: Actions.GetRun
  defdelegate list_runs(opts \\ []), to: Actions.ListRuns
  defdelegate count_attention(opts \\ []), to: Actions.CountAttention
  defdelegate list_waits(opts \\ []), to: Actions.ListWaits
  defdelegate update_run(run, attrs), to: Actions.UpdateRun

  defdelegate append_run_events(run_id, os_process_id, lines), to: Actions.AppendRunEvents
  defdelegate broadcast_output_saved(task), to: Actions.BroadcastOutputSaved
  defdelegate list_run_events(run, opts \\ []), to: Actions.ListRunEvents
  defdelegate parse_transcript(lines), to: Actions.ParseTranscript

  defdelegate build_prompt(opts), to: Actions.BuildPrompt
  defdelegate list_turn_files(task), to: Actions.ListTurnFiles
  defdelegate read_turn_files(files), to: Actions.ReadTurnFiles
end
