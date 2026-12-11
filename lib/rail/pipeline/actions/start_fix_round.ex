defmodule Rail.Pipeline.Actions.StartFixRound do
  @moduledoc """
  What a person's Send in the Review tray does: the review agent's run is reopened and resumed on the findings to
  fix, those ruled Fix and those nobody has ruled that it recommends fixing, a carried one included, with their
  rules and places, then the sender's unsent finding, diff and screen comments, as one message that asks only for
  a fix plan, and the task stays at Review. The round's
  fix plan records the branch's HEAD, so only commits past it count as the planning turn's. With nothing
  to send it reads Finish review, which finishes the review and takes the pull request out of draft. After that, at
  Finalize and after the merge until cleanup, a Send of comments resumes the review agent on them alone, and a task
  a teammate marked ready is not ready any more, since changes are coming.

  While the round's fix plan waits on approval, a Send carries only what changed since the last one: rulings and
  new comments, for a revised plan. A round that changes down to nothing ends as Finish review does, and so does a
  Send on a plan left with nothing to fix and no comment, or with nothing to fix and comments the lead's turn ended
  without planning for.

  Every Send, Finish review included, first files the findings ruled New issue, once its gates pass. While a fix plan
  waits, a Send of new issues alone files them and leaves the plan waiting.

  What was ruled and sent is learned from, since a ruling can change until now: a Fix on a suppressed finding
  overrides its rule, and every other Fix and every comment is a correction.
  """

  import Ecto.Query
  import Rail.Pipeline.Utils.BroadcastDiffComments
  import Rail.Pipeline.Utils.BroadcastFindingComments
  import Rail.Pipeline.Utils.BroadcastPipelineChanged
  import Rail.Pipeline.Utils.BroadcastScreenComments
  import Rail.Pipeline.Utils.CiPlatforms
  import Rail.Pipeline.Utils.FinishReview
  import Rail.Pipeline.Utils.PassingCi
  import Rail.Pipeline.Utils.ReopenReviewRun
  import Rail.Pipeline.Utils.SendBack
  import Rail.Pipeline.Utils.UnmarkReady
  import Rail.Pipeline.Utils.WriteFixPlan

  alias Rail.Git
  alias Rail.Learnings
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DiffComment
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.FindingComment
  alias Rail.Pipeline.Schemas.FindingPlace
  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.ScreenComment
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Scope

  @plan_steps "Plan the round before anything changes: read the code each finding and comment touches and save one fix plan with `save_fix_plan` that says, for each finding by its key and each comment by its number, what will change or why nothing will. Change nothing in the checkout and commit nothing: end your turn once the plan is saved. The human approves it in Rail, and that is what starts the engineer."

  @revise_steps "Revise the fix plan to match and save it again with `save_fix_plan`, covering every finding now ruled Fix and every comment of the round, then end your turn. Change nothing in the checkout and commit nothing."

  @new_issue_rules "Each is a follow-up outside this task: change nothing for it on the branch, leave it out of every fix plan, and never save it with `save_finding`."

  @comment_rules "The comments are not findings: never save one with `save_finding`. Open a screen comment's picture at the path it gives, and open every picture a comment attaches, at each `Image attached:` path under it, before you plan for it."

  @doc """
  Sends the Review tray of the scope user on `run`, the task's Review run. Returns `{:ok, run}` as it now stands, or
  `{:error, reason}` while the run works, there is nothing left to start, nothing changed
  while a fix plan waits, a review with nothing to fix would finish on a commit CI has not passed or with findings
  nobody has ruled, the tracker refused a new issue, or the task is cleaned up or not yet at Review.
  """
  def start_fix_round(%Scope{} = scope, %Run{} = run) do
    run = Run |> Repo.get!(run.id) |> Repo.preload([task: [:issue, :project, runs: :role]], force: true)
    findings = Pipeline.list_findings(run.task)
    passes = Pipeline.read_review(run.task)
    finished? = run.task.stage != :review or (passes != [] and List.last(passes).finished_at != nil)

    fix = if run.task.stage == :review, do: Enum.filter(findings, &Finding.outstanding?/1), else: []
    awaiting = if run.task.stage == :review, do: Enum.filter(findings, &Finding.awaiting_issue?/1), else: []
    waiting = waiting_plan(Pipeline.read_fix_plan(run.task))
    changes = if waiting, do: FixPlan.calculate_ruling_changes(waiting, run.task, findings).unsent, else: []
    carried = carried(waiting, run.task, findings)

    with :ok <- startable(run.task, passes),
         claimed = claim(scope, run.task),
         comments = claimed.finding ++ claimed.diff ++ claimed.screen,
         :ok <- changed(waiting, carried, changes, comments, fix, awaiting),
         :ok <- sendable(run.task, finished?, fix, carried ++ comments),
         :ok <- ruled(finished?, fix, carried ++ comments, findings),
         {:ok, filed} <- filing(scope, run, awaiting, claimed) do
      sent = claimed |> Map.put(:fix, fix) |> Map.put(:filed, filed)
      send_round(run, waiting, carried, sent, changes, length(passes))
    end
  end

  defp send_round(%Run{} = run, waiting, carried, %{fix: fix, filed: filed} = sent, changes, round) do
    comments = sent.finding ++ sent.diff ++ sent.screen

    cond do
      waiting != nil and fix == [] and carried == [] and comments == [] -> finish(run, waiting, filed)
      waiting != nil and changes == [] and comments == [] -> record_filed(run, waiting, filed)
      waiting != nil -> revise(run, waiting, sent, changes)
      fix == [] and comments == [] -> finish(run, nil, filed)
      true -> resume(run, sent, round)
    end
  end

  defp waiting_plan(%FixPlan{approved_at: nil} = fix_plan), do: fix_plan
  defp waiting_plan(_none_or_approved), do: nil

  defp carried(nil, %Task{}, _findings), do: []

  defp carried(%FixPlan{} = waiting, %Task{} = task, findings) do
    if FixPlan.state(waiting, task, findings) in [:writing, :revising], do: [], else: waiting.comments
  end

  defp changed(%FixPlan{}, [], [], [], [], _awaiting), do: :ok
  defp changed(%FixPlan{}, _carried, [], [], _fix, []), do: {:error, :fix_plan_waiting}
  defp changed(_waiting, _carried, _changes, _comments, _fix, _awaiting), do: :ok

  defp startable(%Task{cleaned_up_at: %DateTime{}}, _passes), do: {:error, :cleaned_up}

  defp startable(%Task{stage: stage}, _passes) when stage not in [:review, :finalize, :merged],
    do: {:error, {:invalid_stage, stage}}

  defp startable(%Task{} = task, passes) do
    cond do
      Task.running?(task) -> {:error, :stage_running}
      passes == [] -> {:error, :nothing_to_start}
      true -> :ok
    end
  end

  defp sendable(%Task{}, true, _fix, []), do: {:error, :nothing_to_start}
  defp sendable(%Task{}, true, _fix, _comments), do: :ok

  defp sendable(%Task{} = task, false, [], []) do
    cond do
      ci_platforms(task) == [] -> :ok
      passing_ci(task) -> :ok
      true -> {:error, :ci_not_passed}
    end
  end

  defp sendable(%Task{}, false, _fix, _comments), do: :ok

  defp ruled(false, [], [], findings) do
    case Enum.count(findings, &Finding.undecided?/1) do
      0 -> :ok
      count -> {:error, {:undecided_findings, count}}
    end
  end

  defp ruled(_finished, _fix, _comments, _findings), do: :ok

  defp claim(%Scope{user: %{id: user_id}}, %Task{id: task_id}) do
    now = DateTime.utc_now()

    {_claimed, finding} =
      Repo.update_all(
        from(c in FindingComment,
          where: c.task_id == ^task_id and c.user_id == ^user_id and c.status == :unsent,
          select: c
        ),
        set: [status: :sent, updated_at: now]
      )

    {_claimed, diff} =
      Repo.update_all(
        from(c in DiffComment, where: c.task_id == ^task_id and c.user_id == ^user_id and c.status == :unsent, select: c),
        set: [status: :sent, updated_at: now]
      )

    {_claimed, screen} =
      Repo.update_all(
        from(c in ScreenComment,
          where: c.task_id == ^task_id and c.user_id == ^user_id and c.status == :unsent,
          select: c
        ),
        set: [status: :sent, updated_at: now]
      )

    %{
      finding: finding |> Repo.preload(:finding) |> FindingComment.calculate_order(),
      diff: DiffComment.calculate_order(diff),
      screen: Enum.sort_by(screen, &{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id})
    }
  end

  defp claim(%Scope{}, %Task{}), do: %{finding: [], diff: [], screen: []}

  defp filing(%Scope{}, %Run{}, [], _claimed), do: {:ok, []}

  defp filing(%Scope{} = scope, %Run{} = run, awaiting, claimed) do
    with {:ok, filed} <- Pipeline.file_finding_issues(scope, run.task, awaiting),
         %{finished_at: nil} <- run.task |> Pipeline.read_review() |> List.last() do
      {:ok, filed}
    else
      {:error, reason, _filed} ->
        unsend(claimed)
        {:error, reason}

      %{finished_at: %DateTime{}} ->
        unsend(claimed)
        {:error, :nothing_to_start}
    end
  end

  # coveralls-ignore-start (only two Sends racing for one finding's row lock reach it)
  defp record_filed(%Run{}, %FixPlan{}, []), do: {:error, :fix_plan_waiting}
  # coveralls-ignore-stop

  defp record_filed(%Run{} = run, %FixPlan{round: round}, filed) do
    note =
      join([
        sent_line([{length(filed), "new issue"}]),
        "The human filed these findings as new issues while fix round #{round}'s plan waited on approval. #{@new_issue_rules}",
        Enum.map(filed, &new_issue/1)
      ])

    send_back(run.task, :review_lead, note)
    broadcast_pipeline_changed(run.task)
    {:ok, run}
  end

  defp finish(%Run{} = run, waiting, filed) do
    if waiting, do: :ok = write_fix_plan(run.task, nil)

    note =
      join([
        filed != [] && sent_line([{length(filed), "new issue"}]),
        "Finish review: nothing was ruled Fix.",
        filed != [] && "The human filed these findings as new issues. #{@new_issue_rules}",
        Enum.map(filed, &new_issue/1)
      ])

    send_back(run.task, :review_lead, note)
    _task = finish_review(run.task)

    {:ok, finished} =
      run |> Run.changeset(%{completed_at: DateTime.utc_now(), stage_outcome: :done, error: nil}) |> Repo.update()

    broadcast_pipeline_changed(run.task)
    {:ok, finished}
  end

  defp resume(%Run{} = run, sent, round) do
    comments = numbered(sent, 1, run.task)
    note = note(sent, comments, round, run.task)

    fix_plan = %FixPlan{
      round: round,
      head: if(Task.checkout_present?(run.task), do: Git.branch_fingerprint(run.task)[:head_sha]),
      findings: Enum.map(sent.fix, &%FixPlan.Finding{key: &1.key, title: &1.title}),
      comments: Enum.map(comments, &elem(&1, 0))
    }

    start(run, note, sent, sent.fix, {fix_plan, Pipeline.read_fix_plan(run.task)})
  end

  defp revise(%Run{} = run, %FixPlan{} = waiting, sent, changes) do
    known = MapSet.new(waiting.findings, & &1.key)
    added = Enum.reject(sent.fix, &MapSet.member?(known, &1.key))
    comments = numbered(sent, length(waiting.comments) + 1, run.task)
    note = revision_note(waiting, changes, added, comments, sent)

    fix_plan = %{
      waiting
      | findings: Enum.map(sent.fix, &%FixPlan.Finding{key: &1.key, title: &1.title}),
        comments: waiting.comments ++ Enum.map(comments, &elem(&1, 0))
    }

    start(run, note, sent, added, {fix_plan, waiting})
  end

  defp start(%Run{} = run, note, sent, learned, {fix_plan, before}) do
    {:ok, role} = Roles.get_role(id: run.role_id)

    with {1, [reopened]} <- reopen_review_run(run, note),
         :ok <- write_fix_plan(run.task, fix_plan),
         send_back(run.task, :review_lead, note),
         :ok <- unmark_ready(run.task),
         {:ok, os_process} <- Pipeline.start_review_run(%{reopened | task: run.task, role: role}) do
      {overrides, corrections} = Enum.split_with(learned, &is_binary(&1.suppressed_by_id))
      {:ok, _flagged} = Learnings.record_overrides(run.task, overrides)
      {:ok, _learned} = Learnings.record_corrections(run.task, corrections ++ sent.finding ++ sent.diff ++ sent.screen)
      sent(run.task, sent, os_process.run)
    else
      {0, []} ->
        unsend(sent)
        {:error, :stage_running}

      {:error, {:spawn_failed, _reason, %Run{} = failed}} ->
        :ok = write_fix_plan(run.task, before)
        :ok = remark_ready(run.task)
        spawn_failed(run.task, sent, failed)

      {:error, :dispatch_disabled} ->
        :ok = write_fix_plan(run.task, before)
        :ok = remark_ready(run.task)
        unstarted(run, sent, :dispatch_disabled)
    end
  end

  defp remark_ready(%Task{marked_ready_at: nil}), do: :ok

  defp remark_ready(%Task{id: id, marked_ready_at: marked_at, marked_ready_by_id: marked_by_id}) do
    {_count, _rows} =
      Repo.update_all(from(t in Task, where: t.id == ^id and is_nil(t.marked_ready_at)),
        set: [marked_ready_at: marked_at, marked_ready_by_id: marked_by_id, updated_at: DateTime.utc_now()]
      )

    :ok
  end

  defp sent(%Task{} = task, %{finding: finding, diff: diff, screen: screen}, %Run{} = run) do
    for user_id <- finding |> Enum.map(& &1.user_id) |> Enum.uniq(), do: broadcast_finding_comments(task.id, user_id)
    if diff != [], do: broadcast_diff_comments(task.id, :everyone)
    for user_id <- screen |> Enum.map(& &1.user_id) |> Enum.uniq(), do: broadcast_screen_comments(task.id, user_id)
    broadcast_pipeline_changed(task)

    {:ok, run}
  end

  defp spawn_failed(%Task{} = task, sent, %Run{} = failed) do
    unsend(sent)
    sent(task, sent, failed)
  end

  defp unstarted(%Run{} = before, sent, reason) do
    {:ok, _settled} =
      Run
      |> Repo.get!(before.id)
      |> Run.changeset(%{
        status: :finished,
        stage_outcome: before.stage_outcome,
        completed_at: before.completed_at,
        error: before.error
      })
      |> Repo.update()

    unsend(sent)
    {:error, reason}
  end

  defp unsend(%{finding: finding, diff: diff, screen: screen}) do
    for {schema, comments} <- [{FindingComment, finding}, {DiffComment, diff}, {ScreenComment, screen}],
        comments != [] do
      ids = Enum.map(comments, & &1.id)

      Repo.update_all(from(c in schema, where: c.id in ^ids and c.status == :sent),
        set: [status: :unsent, updated_at: DateTime.utc_now()]
      )
    end

    :ok
  end

  defp numbered(%{finding: finding, diff: diff, screen: screen}, first, %Task{} = task) do
    screens = if screen == [], do: [], else: Pipeline.list_screens(task)

    comments =
      Enum.map(finding, &{:finding, "On a finding", "#{&1.finding.key} · #{&1.label}", &1}) ++
        Enum.map(diff, &{:diff, "On the diff", "#{Path.basename(&1.path)}:#{&1.line}", &1}) ++
        Enum.map(screen, &{:screen, "On a screen", &1.label, &1})

    comments
    |> Enum.with_index(first)
    |> Enum.map(fn {{kind, on, place, comment}, n} ->
      images = comment.images || []

      {%FixPlan.Comment{number: n, kind: kind, place: place, text: comment.body, images: images},
       "#{n}. #{on}:\n#{block(comment, screens, task.scratch_path)}#{attached(images, task)}"}
    end)
  end

  defp attached(images, %Task{scratch_path: scratch_path}),
    do: Enum.map_join(images, &"\nImage attached: #{Path.join([scratch_path, "attachments", &1])}")

  defp block(%FindingComment{} = comment, _screens, _scratch_path), do: FindingComment.calculate_block(comment)
  defp block(%DiffComment{} = comment, _screens, _scratch_path), do: DiffComment.calculate_block(comment)

  defp block(%ScreenComment{} = comment, screens, scratch_path),
    do: ScreenComment.calculate_block(comment, Enum.find(screens, &(&1.key == comment.key)), scratch_path)

  defp note(%{fix: fix, filed: filed}, comments, round, %Task{}) do
    sections = [
      sent_line([{length(fix), "finding"}, {length(filed), "new issue"}, {length(comments), "comment"}]),
      opening(fix, comments, round),
      Enum.map(fix, &finding/1),
      filed != [] && "The human filed these findings as new issues. #{@new_issue_rules}",
      Enum.map(filed, &new_issue/1),
      Enum.map(comments, &elem(&1, 1)),
      comments != [] && @comment_rules,
      @plan_steps
    ]

    join(sections)
  end

  defp revision_note(%FixPlan{round: round}, changes, added, comments, %{filed: filed}) do
    rulings =
      Enum.map(changes, fn change ->
        ~s(<ruling_change key="#{change.key}" was="#{ruling(change.was)}" now="#{ruling(change.now)}">\n#{change.title}\n</ruling_change>)
      end)

    sections = [
      sent_line([{length(changes), "changed ruling"}, {length(filed), "new issue"}, {length(comments), "comment"}]),
      "The human changed fix round #{round} while its plan waited on approval. #{@revise_steps}",
      rulings != [] && "These rulings changed since the last Send. Leave a finding no longer ruled Fix out of the plan:",
      rulings,
      added != [] && "Now ruled Fix, whole:",
      Enum.map(added, &finding/1),
      filed != [] && "The human filed these findings as new issues. #{@new_issue_rules}",
      Enum.map(filed, &new_issue/1),
      comments != [] && "New comments, numbered on from the round's:",
      Enum.map(comments, &elem(&1, 1)),
      comments != [] && @comment_rules
    ]

    join(sections)
  end

  defp join(sections), do: (sections |> List.flatten() |> Enum.filter(&is_binary/1) |> Enum.join("\n\n")) <> "\n"

  defp sent_line(parts) do
    said = for {count, word} <- parts, count > 0, do: if(count == 1, do: "1 #{word}", else: "#{count} #{word}s")

    case said do
      [one] -> "Sent #{one}."
      many -> "Sent #{Enum.join(Enum.drop(many, -1), ", ")} and #{List.last(many)}."
    end
  end

  defp ruling(:fix), do: "Fix"
  defp ruling(:skip), do: "Don't fix"
  defp ruling(:new_issue), do: "New issue"

  defp opening([], comments, round),
    do:
      "Start fix round #{round} on the human's #{count(comments, "comment")}. Nothing is ruled Fix this time: the comments are all of it."

  defp opening(fix, [], round),
    do:
      "Start fix round #{round}. The human ruled these #{length(fix)} findings Fix, and they are all of them: anything not here was ruled Don't fix, filed as a new issue, or is already fixed."

  defp opening(fix, comments, round),
    do:
      "Start fix round #{round}. The human ruled these #{length(fix)} findings Fix, and they are all of them: anything not here was ruled Don't fix, filed as a new issue, or is already fixed. Their #{count(comments, "comment")} follow the findings."

  defp count(items, word) when length(items) == 1, do: "1 #{word}"
  defp count(items, word), do: "#{length(items)} #{word}s"

  defp finding(%Finding{} = finding) do
    still = if finding.status == :not_fixed, do: ~s( still_failing="true"), else: ""

    places =
      finding.places
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {place, n} -> "#{n}. #{FindingPlace.describe(place)}#{label(place)}" end)

    String.trim("""
    <finding key="#{finding.key}" severity="#{finding.severity}" kind="#{finding.kind}"#{still}>
    #{finding.title}

    Rule: #{finding.rule}
    Problem: #{finding.problem}
    Where: #{Finding.where(finding)}
    Fix: #{finding.fix}
    Places:
    #{places}
    </finding>
    """)
  end

  defp new_issue(%Finding{issue: issue} = finding),
    do: ~s(<new_issue key="#{finding.key}" identifier="#{issue.identifier}">\n#{finding.title}\n</new_issue>)

  defp label(%FindingPlace{label: label}) when is_binary(label), do: ", #{label}"
  defp label(%FindingPlace{}), do: ""
end
