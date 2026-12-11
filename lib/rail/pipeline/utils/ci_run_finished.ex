defmodule Rail.Pipeline.Utils.CiRunFinished do
  @moduledoc """
  Where a finished CI run leaves the engineer's run it ran on.

  Each platform's CI runs at once, so the run waits until the last of them exits, and only a pass on every platform
  counts. A pass is what lets the branch be pushed, and a commit that asked for review
  then gets it: the engineer's work goes on to the next stage. A message sent while CI ran comes first: the stage
  stays open with review still asked for, and the turn that answers it sends the work on. A failure goes back to the
  engineer with the output that says why, until it has failed three times in a
  row with nobody stepping in; then it waits for a person. A platform whose CI lost its sandbox before it finished,
  with nobody stopping it, runs again on the same commit, once in a row.
  """

  import Rail.Pipeline.Utils.CiOutput
  import Rail.Pipeline.Utils.OpenPullRequest
  import Rail.Pipeline.Utils.PlatformCi
  import Rail.Pipeline.Utils.PlatformName
  import Rail.Pipeline.Utils.StartCi

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Scope
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  @failure_limit 3
  @lost_limit 2
  @tail_lines 150
  @failure_lines 300
  @block_lines 60
  @stacktrace_lines 20
  @failure_heading ~r/^( *)\d+\) (?:test |doctest |property |\S+: failure on setup_all callback)/

  @doc "Finishes `run` after `os_process`, one platform's CI, exited."
  def ci_run_finished(%Run{task: %Task{} = task} = run, %OsProcess{head_sha: commit} = os_process) do
    platforms = platform_ci(task, commit, [%{os_process | status: :finished, exit_code: run.exit_code}])
    failed = for %{state: :failed, os_process: failed} <- platforms, do: failed

    cond do
      Enum.any?(platforms, &(&1.state == :running)) ->
        update(run, %{status: :running, exit_code: nil, error: nil})

      Enum.any?(failed, &stopped?/1) ->
        settle(update(run, %{exit_code: -1}), os_process, failed)

      Enum.any?(failed, &(not lost?(&1))) ->
        real = Enum.reject(failed, &lost?/1)
        settle(update(run, %{exit_code: hd(real).exit_code}), os_process, real)

      failed != [] ->
        rerun(run, failed)

      Enum.any?(platforms, &(&1.state == :pending)) ->
        restart(run)

      true ->
        settle(update(run, %{exit_code: 0}), os_process, [])
    end
  end

  defp lost?(%OsProcess{exit_code: -1, ended_reason: reason}) when reason in [:sandbox_lost, :finished], do: true
  defp lost?(%OsProcess{}), do: false

  defp stopped?(%OsProcess{exit_code: -1} = os_process), do: not lost?(os_process)
  defp stopped?(%OsProcess{}), do: false

  defp rerun(%Run{task: %Task{} = task} = run, lost) do
    earlier = Tools.list_os_processes(task_id: task.id, kind: :ci)
    why = lost |> Enum.map(&why_lost/1) |> Enum.uniq() |> Enum.join(" ")

    if Enum.any?(lost, &(losses_in_a_row(&1, earlier) >= @lost_limit)) do
      update(run, %{
        exit_code: -1,
        review_on_ci_pass: false,
        error:
          "CI lost its sandbox twice in a row before it finished, so it was not run again. #{why} " <>
            "Run it again from the diff when ready."
      })
    else
      Pipeline.append_run_events(run.id, nil, [
        "[rail] #{Enum.map_join(lost, " and ", &"#{platform_name(&1.platform)}'s CI")} lost its sandbox before " <>
          "it finished, so CI runs again. #{why}"
      ])

      restart(run)
    end
  end

  defp losses_in_a_row(%OsProcess{} = lost, earlier) do
    earlier
    |> Enum.filter(&(&1.platform == lost.platform))
    |> Enum.take_while(&lost?/1)
    |> length()
  end

  defp why_lost(%OsProcess{sandbox_id: id}) do
    case id && Repo.get(Sandbox, id) do
      %Sandbox{note: "" <> note} -> note
      _gone -> "Its sandbox is gone."
    end
  end

  defp restart(%Run{} = run) do
    case start_ci(run) do
      {:ok, _started} -> %{Repo.get!(Run, run.id) | task: run.task, role: run.role}
      {:error, %Run{} = failed_run} -> %{failed_run | task: run.task, role: run.role}
    end
  end

  defp settle(%Run{exit_code: 0, task: %Task{} = task} = run, %OsProcess{} = os_process, []) do
    case Git.push_branch(Scope.for_system(), task, os_process) do
      :ok when run.review_on_ci_pass and is_binary(run.pending_chat) ->
        Pipeline.append_run_events(run.id, nil, [
          "[rail] CI passed and the branch is pushed. It goes to Review once the engineer has answered the message " <>
            "sent while CI ran."
        ])

        %{update(run, %{ci_failure_streak: 0, error: nil}) | task: open_pull_request(task, run)}

      :ok ->
        attrs = %{ci_failure_streak: 0, error: nil, review_on_ci_pass: false, stage_outcome: :done}
        pushed = %{update(run, attrs) | task: open_pull_request(task, run)}
        if run.review_on_ci_pass, do: review(pushed), else: pushed

      {:error, reason} ->
        update(run, %{
          review_on_ci_pass: false,
          error: "CI passed, but the branch could not be pushed: #{describe(reason)}"
        })
    end
  end

  defp settle(%Run{exit_code: -1} = run, %OsProcess{}, _failed) do
    update(run, %{
      review_on_ci_pass: false,
      error: "CI was stopped before it finished. Run it again from the diff when ready."
    })
  end

  defp settle(%Run{ci_failure_streak: streak} = run, %OsProcess{}, _failed) when streak + 1 >= @failure_limit do
    update(run, %{
      ci_failure_streak: streak + 1,
      review_on_ci_pass: false,
      error:
        "CI failed #{streak + 1} times in a row, so it was not sent back again. Read its output, then message the engineer or run CI again."
    })
  end

  defp settle(%Run{ci_failure_streak: streak} = run, %OsProcess{}, failed) do
    Pipeline.append_run_events(run.id, nil, [
      "[rail] CI failed, so its output went back to the engineer (#{streak + 1} of #{@failure_limit})."
    ])

    briefed =
      update(run, %{
        ci_failure_streak: streak + 1,
        review_on_ci_pass: false,
        pending_answer: Enum.map_join(failed, "\n", &note(run, &1, length(failed) > 1)),
        status: :running,
        error: nil
      })

    {:ok, role} = Roles.get_role(id: run.role_id)

    case Pipeline.start_engineer_run(%{briefed | role: role}) do
      {:ok, %OsProcess{run: %Run{} = resumed}} ->
        resumed

      {:error, {:spawn_failed, _reason, %Run{} = failed}} ->
        failed

      {:error, :dispatch_disabled} ->
        update(briefed, %{status: :finished, error: "Dispatch is off, so the engineer was not resumed."})
    end
  end

  defp review(%Run{} = pushed) do
    case Pipeline.send_to_next_stage(pushed) do
      {:ok, %Run{} = sent} ->
        %{sent | task: pushed.task, role: pushed.role}

      {:error, reason} ->
        Pipeline.append_run_events(pushed.id, nil, [
          "[rail] CI passed, but the work was not sent to review: #{describe(reason)}"
        ])

        pushed
    end
  end

  defp note(%Run{} = run, %OsProcess{exit_code: exit_code} = os_process, named?) do
    how = if exit_code == 124, do: "timed out and was stopped", else: "exited with code #{exit_code}"
    command = if named?, do: "#{platform_name(os_process.platform)}'s CI", else: "`#{os_process.command}`"
    lines = os_process |> ci_output() |> String.split("\n")
    tail_start = max(length(lines) - @tail_lines, 0)
    blocks = failure_blocks(lines, tail_start)

    {shown, _used} =
      Enum.reduce_while(blocks, {[], 0}, fn block, {shown, used} ->
        size = length(block)
        if used + size <= @failure_lines, do: {:cont, {[block | shown], used + size}}, else: {:halt, {shown, used}}
      end)

    """
    CI failed on the last commit: #{command} #{how}.
    #{failing_tests(Enum.reverse(shown), length(blocks) - length(shown))}
    The end of its output:

    ```
    #{lines |> Enum.drop(tail_start) |> Enum.join("\n") |> String.trim()}
    ```

    Its whole output is in `#{os_process.stream_path}`, in your sandbox. Search it for any failure the above leaves out.

    #{next_step(run)}
    """
  end

  defp failure_blocks(lines, tail_start) do
    for {line, at} <- Enum.with_index(lines),
        at < tail_start,
        [_heading, indent] <- [Regex.run(@failure_heading, line)] do
      lines
      |> Enum.drop(at + 1)
      |> Enum.take_while(&(String.trim(&1) == "" or String.starts_with?(&1, indent <> " ")))
      |> then(&[line | &1])
      |> Enum.reverse()
      |> Enum.drop_while(&(String.trim(&1) == ""))
      |> Enum.reverse()
      |> cut_block(indent)
    end
  end

  defp cut_block(block, _indent) when length(block) <= @block_lines, do: block

  defp cut_block(block, indent) do
    {before, from_trace} = Enum.split_while(block, &(String.trim(&1) != "stacktrace:"))
    trace = stacktrace(from_trace)
    after_trace = Enum.drop(from_trace, length(trace))
    head = Enum.take(before, @block_lines - 2 - length(trace))
    logged = Enum.take(after_trace, @block_lines - 2 - length(head) - length(trace))

    Enum.concat([
      head,
      left_out(indent, length(before) - length(head)),
      trace,
      logged,
      left_out(indent, length(after_trace) - length(logged))
    ])
  end

  defp stacktrace([]), do: []

  defp stacktrace([trace_line | rest]) do
    margin = String.replace(trace_line, ~r/\S.*$/, "")
    Enum.take([trace_line | Enum.take_while(rest, &String.starts_with?(&1, margin <> " "))], @stacktrace_lines)
  end

  defp left_out(_indent, 0), do: []
  defp left_out(indent, count), do: ["#{indent}   … #{count} lines left out here are in the whole output"]

  defp failing_tests([], _more), do: ""

  defp failing_tests(blocks, more) do
    rest = if more > 0, do: "\nIts whole output holds #{more} more of them.\n", else: ""

    """

    Its failing tests, as CI printed them:

    ```
    #{Enum.map_join(blocks, "\n\n", &Enum.join(&1, "\n"))}
    ```
    #{rest}\
    """
  end

  defp next_step(%Run{}) do
    "Fix what it reports and commit the fix. Rail runs CI again on what your turn leaves committed. A failure " <>
      "your change did not cause is still yours to clear, since nothing reaches Review until CI passes: fetch the " <>
      "default branch and merge it in when it has the fix, and otherwise fix the failing test or code here, outside " <>
      "the plan if that is where it is, naming the fix and why in your commit body and report. A flaky test is " <>
      "fixed so it stops flaking. Never end the turn with nothing changed: CI would fail the same way again."
  end

  defp update(%Run{} = run, attrs) do
    {:ok, updated} = run |> Run.changeset(attrs) |> Repo.update()
    %{updated | task: run.task, role: run.role}
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
