defmodule RailTest.Helpers do
  @moduledoc false

  defdelegate create_temp_git_repo(opts \\ []), to: RailTest.GitHelpers
  defdelegate git!(dir, args), to: RailTest.GitHelpers
  defdelegate create_task_checkout(opts \\ []), to: RailTest.GitHelpers

  defdelegate stub_slack(opts \\ []), to: RailTest.TriageHelpers
  defdelegate connect_slack_channel(project, opts \\ []), to: RailTest.TriageHelpers
  defdelegate slack_message_event(channel, fields), to: RailTest.TriageHelpers
  defdelegate triage_project(opts \\ []), to: RailTest.TriageHelpers
  defdelegate triage_with(thread, result), to: RailTest.TriageHelpers
  defdelegate triage_bug(overrides \\ %{}), to: RailTest.TriageHelpers
  defdelegate triage_result(items, overrides \\ %{}), to: RailTest.TriageHelpers
  defdelegate slack_user(team_id, name \\ "Michael"), to: RailTest.TriageHelpers

  defdelegate github_issue_json(overrides \\ %{}), to: RailTest.GithubHelpers
  defdelegate github_issue(project, attrs \\ %{}), to: RailTest.GithubHelpers

  defdelegate stub_vertex(vectors \\ %{}), to: RailTest.LearningsHelpers
  defdelegate stub_vertex_down(), to: RailTest.LearningsHelpers
  defdelegate vector(components), to: RailTest.LearningsHelpers
  defdelegate far(), to: RailTest.LearningsHelpers
  defdelegate learning(project, attrs, overrides \\ []), to: RailTest.LearningsHelpers
  defdelegate learnings_task(project, identifier, stage \\ :engineer), to: RailTest.LearningsHelpers

  @doc "A setup that gives Rail a GCS token, so storage requests reach the `Rail.Issues.Clients.Gcs` stub."
  def stub_gcs_token(_context) do
    Mimic.stub(Goth, :fetch, fn Rail.Goth -> {:ok, %Goth.Token{token: "gcs-token"}} end)
    :ok
  end

  @doc """
  Runs `fun` until its assertions hold, or `timeout` passes.

  Anything a timer drives - a tail poll, a batch tick, a process noticing it has
  exited - lands when the scheduler gets to it, not when a fixed sleep says it
  should. Sleeping for the interval and asserting once passes on an idle machine
  and fails on a loaded one; this waits for the state the test is actually about.
  """
  def eventually(fun, timeout \\ 2_000) when is_function(fun, 0) do
    attempt(fun, System.monotonic_time(:millisecond) + timeout)
  end

  @doc """
  An implementation plan in the sections the Plan prompt asks for, with data changes, every kind of
  decision, cards in several groups with signatures, a sketch and a deleted file, and criteria that skip one.
  """
  def sheet_plan, do: File.read!("test/support/fixtures/sheet_plan.md")

  @doc """
  Puts a session token for `user` on `conn` so requests are authenticated.
  """
  def log_in_user(conn, user) do
    token = Rail.Users.generate_user_session_token(user)

    conn
    |> Map.replace!(:secret_key_base, RailWeb.Endpoint.config(:secret_key_base))
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session(:user_token, token)
  end

  defp attempt(fun, deadline) do
    fun.()
  rescue
    error ->
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(10)
        attempt(fun, deadline)
      else
        reraise error, __STACKTRACE__
      end
  end
end
