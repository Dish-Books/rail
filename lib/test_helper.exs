alias Rail.Projects.Schemas.Project
alias Rail.Roles.Schemas.Role
alias Rail.Tools.Schemas.Backend

run_tmp_dir = Path.join(System.tmp_dir!(), "rt#{System.pid()}")
stop_chrome = fn dir -> System.cmd("pkill", ["-f", "--", "--user-data-dir=#{dir}/"], stderr_to_stdout: true, env: []) end

for stale <- Path.wildcard(Path.join(System.tmp_dir!(), "rt*")),
    {os_pid, ""} <- [Integer.parse(String.trim_leading(Path.basename(stale), "rt"))],
    match?({_out, 1}, System.cmd("kill", ["-0", "#{os_pid}"], stderr_to_stdout: true, env: [])) do
  stop_chrome.(stale)
  File.rm_rf(stale)
end

File.rm_rf!(run_tmp_dir)
File.mkdir_p!(run_tmp_dir)
System.put_env("TMPDIR", run_tmp_dir)
for {"GIT_" <> _rest = name, _value} <- System.get_env(), do: System.delete_env(name)
gitconfig = Path.join(run_tmp_dir, "gitconfig")
File.write!(gitconfig, "[user]\n\tname = Rail Test\n\temail = test@rail.local\n")
System.put_env("GIT_CONFIG_GLOBAL", gitconfig)
Application.put_env(:rail, :cache_root, run_tmp_dir)
Application.put_env(:rail, :github_git_url, Path.join(run_tmp_dir, "github"))
Application.put_env(:rail, :checkout_sync_ms, 0)

ExUnit.after_suite(fn _result ->
  stop_chrome.(run_tmp_dir)
  File.rm_rf(run_tmp_dir)
end)

Mimic.copy(Date)
Mimic.copy(DateTime)
Mimic.copy(File)
Mimic.copy(Goth)
Mimic.copy(Goth.Config)
Mimic.copy(Port)
Mimic.copy(Rail)
Mimic.copy(Rail.Git)
Mimic.copy(Rail.Users)
Mimic.copy(Rail.Initiatives)
Mimic.copy(Rail.Issues)
Mimic.copy(Rail.Learnings)
Mimic.copy(Rail.Mcp)
Mimic.copy(Rail.Pipeline)
Mimic.copy(Rail.Pipeline.Utils.PrepareTurn)
Mimic.copy(Rail.Pipeline.Utils.UpdatePlanBranch)
Mimic.copy(Rail.Tools)
Mimic.copy(Rail.Roles)
Mimic.copy(Rail.Tools.Browser)
Mimic.copy(Rail.Tools.Claude)
Mimic.copy(Rail.Triage)
Mimic.copy(Rail.Tools.BrowserSession)
Mimic.copy(Rail.Tools.Clients.Speech)
Mimic.copy(RailWeb.Endpoint)
Mimic.copy(RailWeb.Utils.MonotonicMs)
Mimic.copy(Rail.Tools.FollowerSupervisor)
Mimic.copy(Rail.Tools.KubeEngine)
Mimic.copy(Rail.Tools.Utils.StartSandbox)
Mimic.copy(Rail.Issues.Tracker)

Req.default_options(adapter: fn req -> raise "Unmocked call to #{req.url}" end)

ExUnit.start(capture_log: true, assert_receive_timeout: 1_000, exclude: [:docker])

Rail.Repo.query!("DROP TRIGGER IF EXISTS refuse_seed_project_update ON projects")

upsert = [on_conflict: {:replace_all_except, [:id, :inserted_at]}, conflict_target: :id]

project =
  Rail.Repo.insert!(
    %Project{
      id: "prj_test_seed",
      name: "Test Project",
      github_repo: "example/test-seed",
      github_installation_id: 1,
      default_branch: "main",
      key: "TST"
    },
    upsert
  )

github_project =
  Rail.Repo.insert!(
    %Project{
      id: "prj_test_seed_github",
      name: "Test GitHub Project",
      github_repo: "example/test-gh",
      github_installation_id: 1,
      default_branch: "main",
      key: "tgh"
    },
    upsert
  )

Rail.Repo.insert!(
  %Backend{
    id: "bkd_test_seed",
    name: :claude,
    executable_path: "/usr/bin/true",
    status: :ready,
    models: [%Backend.Model{id: "claude-opus-5-5", display_name: "Opus 5.5"}]
  },
  upsert
)

for {seeded, prefix} <- [{project, "rol_test_seed"}, {github_project, "rol_test_seed_gh"}],
    stage <- Role.canonical_stages() do
  Rail.Repo.insert!(
    %Role{
      id: "#{prefix}_#{stage}",
      project_id: seeded.id,
      cli: :claude,
      stage: stage,
      name: "#{stage} role",
      model: "claude-opus-5-5",
      system_prompt: "You are the #{stage} agent."
    },
    upsert
  )
end

for name <- ["License check", "Missing strings", "Schema review"] do
  {:ok, _role} = Rail.Roles.get_custom_stage_role(project.id, name)
end

:persistent_term.put({RailTest, :project}, project)
:persistent_term.put({RailTest, :github_project}, github_project)

Rail.Repo.query!(~S"""
CREATE OR REPLACE FUNCTION refuse_seed_project_update() RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'every test shares project %: a test that changes its project tags itself @tag :own_project', OLD.id;
END;
$$ LANGUAGE plpgsql
""")

Rail.Repo.query!(~S"""
CREATE TRIGGER refuse_seed_project_update BEFORE UPDATE ON projects
FOR EACH ROW WHEN (OLD.id IN ('prj_test_seed', 'prj_test_seed_github'))
EXECUTE FUNCTION refuse_seed_project_update()
""")

Rail.Repo.delete_all("oban_jobs")

Ecto.Adapters.SQL.Sandbox.mode(Rail.Repo, :manual)
