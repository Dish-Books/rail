defmodule Rail.Issues.Actions.WriteTestScenarios do
  @moduledoc """
  Runs an agent once on a merged ticket: it reads the ticket and the merged change beside the default branch's code,
  and writes the scenarios the Testing page shows as "From the issue".
  """

  import Ecto.Query

  alias Rail.Git
  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Schemas.TestingScenario
  alias Rail.Pipeline
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Tools

  @timeout to_timeout(minute: 30)
  @stale_after_minutes 45
  @most 12

  @doc """
  Writes the scenarios for `issue` from `merge_sha` and returns `:ok`, or `{:snooze, seconds}` while another pass holds
  it. Runs nothing once the stamp is cleared or past the claim window, so a retried, rescued or late job does nothing.
  """
  def write_test_scenarios(%Issue{id: id, project_id: project_id}, merge_sha) when is_binary(merge_sha) do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    stale = DateTime.shift(now, minute: -@stale_after_minutes)
    cutoff = Issue.calculate_claim_cutoff(now)

    {claimed, _rows} =
      Repo.update_all(
        from(i in Issue,
          where:
            i.id == ^id and i.project_id == ^project_id and i.scenarios_requested_at > ^cutoff and
              (is_nil(i.scenarios_started_at) or i.scenarios_started_at < ^stale)
        ),
        set: [scenarios_started_at: now]
      )

    requested_at = Repo.one(from(i in Issue, where: i.id == ^id, select: i.scenarios_requested_at))

    cond do
      claimed == 1 -> Issue |> Repo.get!(id) |> Repo.preload(:project) |> run(merge_sha)
      is_struct(requested_at, DateTime) and DateTime.after?(requested_at, cutoff) -> {:snooze, 30}
      true -> :ok
    end
  end

  defp run(%Issue{} = issue, sha) do
    dir = scratch_path(issue)

    outcome =
      try do
        pass(issue, sha, dir)
      rescue
        exception ->
          finish(issue, [])
          reraise exception, __STACKTRACE__
      after
        File.rm_rf(dir)
      end

    case outcome do
      {:ok, titles} -> finish(issue, titles)
      {:error, _reason} -> finish(issue, [])
    end
  end

  defp pass(%Issue{} = issue, sha, dir) do
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "ticket.md"), "# #{issue.identifier} #{issue.title}\n\n#{issue.description}")

    with {:ok, role} <- Roles.get_role(project_id: issue.project_id, stage: :qa),
         {:ok, change} <- Git.read_merged_change(issue.project, sha),
         :ok <- File.write(Path.join(dir, "change.diff"), change),
         {:ok, _output} <- agent(role, issue, sha, dir) do
      read_result(dir)
    end
  end

  defp agent(role, issue, sha, dir) do
    checkout = Rail.k8s().seed_checkout

    args =
      Tools.build_args(
        prompt: Pipeline.build_prompt(context_snippet: brief(issue, sha, dir)),
        model: role.model,
        reasoning_effort: to_string(role.reasoning_effort || :medium),
        work_dir: checkout
      )

    Tools.run_agent(role, args,
      cd: checkout,
      mounts: [dir],
      result_path: Path.join(dir, "result.json"),
      timeout: @timeout
    )
  end

  defp read_result(dir) do
    with {:ok, body} <- File.read(Path.join(dir, "result.json")),
         {:ok, %{"scenarios" => titles}} when is_list(titles) <- Jason.decode(body) do
      titles =
        titles
        |> Enum.filter(&is_binary/1)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.take(@most)

      {:ok, titles}
    else
      _unreadable -> {:error, :no_result}
    end
  end

  defp finish(%Issue{id: id, project_id: project_id}, titles) do
    {:ok, _written} =
      Repo.transaction(fn ->
        locked = Repo.one!(from(i in Issue, where: i.id == ^id and i.project_id == ^project_id, lock: "FOR UPDATE"))
        added = if Issue.writing_scenarios?(locked), do: Enum.map(titles, &TestingScenario.agent/1), else: []
        locked |> Issue.scenarios_written_changeset(locked.testing_scenarios ++ added) |> Repo.update!()
      end)

    Phoenix.PubSub.broadcast(Rail.PubSub, "testing", {:testing_changed, id})
    :ok
  end

  defp scratch_path(%Issue{id: id, project_id: project_id, scenarios_started_at: %DateTime{} = claimed}),
    do: Path.join([Rail.scratch_root(), project_id, "testing", "#{id}-#{DateTime.to_unix(claimed)}"])

  defp brief(%Issue{} = issue, sha, dir) do
    String.trim("""
    #{issue.identifier}, "#{issue.title}", was merged as commit #{sha}. Write the test scenarios a person follows on Rail's Testing page to check what shipped.

    The ticket is #{dir}/ticket.md, and the merged change, as `git show` prints it, is #{dir}/change.diff. Your working directory is a checkout of the project's default branch, which may be from before the merge: read the code around the change there where you need to.

    Each scenario is one sentence a tester can follow in the running app: what to do, then what they should see. Cover every acceptance criterion, and the cases the ticket says must not happen. Leave out anything only the code or the tests can show. Write between 3 and #{@most}, in the order a tester would work through them.

    You are reading the code, not changing it: write no files and change nothing in the checkout. Hand your result in last: call `submit_result` with `{"scenarios": ["...", "..."]}` as `result`.
    """)
  end
end
