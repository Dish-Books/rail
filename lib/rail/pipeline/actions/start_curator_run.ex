defmodule Rail.Pipeline.Actions.StartCuratorRun do
  @moduledoc """
  Spawns the project's curator on a task marked ready: it reads what the task taught and proposes rule changes a
  person approves or rejects beside its conversation, before a tech lead can approve or merge.
  """

  alias Rail.Learnings.Schemas.Learning
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools

  @doc """
  Spawns `run`'s curator. A resumed conversation is told the task came back only with `new_pass: true`, not on Retry.
  Returns whatever `Tools.start_os_process/2` does.
  """
  def start_curator_run(%Run{task: %Task{} = task, role: %Role{stage: :curator} = role} = run, opts \\ []) do
    task = Repo.preload(task, [:project, :issue], force: true)
    dir = Path.join(task.scratch_path, "learnings")
    again? = Keyword.get(opts, :new_pass, false) and Run.resumable?(run)

    prompt =
      Pipeline.build_prompt(
        task: task,
        context_snippet: if(again?, do: again(task, dir), else: brief(task, dir)),
        pending_answer: run.pending_answer,
        conversation_id: run.conversation_id
      )

    args =
      Tools.build_args(
        prompt: prompt,
        model: role.model,
        reasoning_effort: role.reasoning_effort || "high",
        system_prompt: role.system_prompt,
        conversation_id: run.conversation_id,
        work_dir: task.checkout_path
      )

    Tools.start_os_process(run, args)
  end

  defp brief(%Task{issue: issue} = task, dir) do
    String.trim("""
    #{issue.identifier}, "#{issue.title}", was marked ready for review. Read what happened on it and propose how the project's rules should change because of it. A person reads each proposal beside this conversation and approves or rejects it, and can ask you here to change one or add another. A tech lead cannot approve or merge the task until every proposal is decided. You only propose: nothing changes the rules until a proposal is approved.

    Everything is in #{dir}:

    - ticket.md and plan.md, what was asked for and how it was planned.
    - findings.md, every review and QA finding with who decided it and how.
    - questions.md, every question an agent asked and who answered it.
    - transcripts/, each run's transcript, named by stage.
    - compare.diff, when it is there: what people changed after Review last read the code.
    - rules.md, the project's rules, each under its id. A rule already being promoted says so, with the proposal or issue doing it.
    - observations.md, the corrections already recorded for this task.
    - proposals.md, what you or an earlier curator proposed on this task and how each was decided. Do not propose a rejected one again.

    The checkout is #{task.checkout_path}. Read it to check whether the code a rule names still exists. Change nothing in it or in #{dir}.

    #{Learning.writing_guide()}

    Save each proposal with `save_learning_proposal`:

    - `add` drafts a new rule. Cite in `evidence` the ids from observations.md it comes from, such as a person's answer or comment: they become its sources once approved, and a decision rule from an answer is how Rail answers the same question again.
    - `rewrite` refines the rule named in `target` with new wording, which replaces it once approved. It must change the rule itself.
    - `retire` removes the rule named in `target` when its code is gone or this task contradicts it.
    - `promote` moves the rule named in `target`, when runs keep breaking it, to `promote_to`: `credo_check`, `role_prompt` or `claude_md`. Approving it opens an issue to do that, titled with your `title`: name the change it makes, such as "A Credo check refuses Repo calls in a LiveView", never "Promote a rule". Propose it this way, never in a rewrite's why.
      Check first that the move is not already underway. Do not promote a rule rules.md says is already being promoted. Then search the project's tickets with `search_issues` for the check, prompt line or CLAUDE.md line it would add, and open the near ones with `get_issue`. When an unfinished ticket already does it, propose nothing and say which ticket in your summary of the turn.

    Nothing you do not propose becomes a rule: a person's corrections on this task are only in observations.md until you propose them and a person approves.

    To change a proposal you saved, save it again with its `proposal` id, giving only what changes. A proposal a person already decided can no longer change. Save nothing for a task that taught nothing new, and say so.

    End each turn with what you saved, in two or three sentences.
    """)
  end

  defp again(%Task{issue: issue}, dir) do
    String.trim("""
    #{issue.identifier} went back for more work and was marked ready for review again. The files in #{dir} are written afresh, and proposals.md says how each of your proposals was decided. Read what changed since your last pass, and propose only what it adds. Save, revise and end your turn as before.
    """)
  end
end
