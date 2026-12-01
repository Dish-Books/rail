defmodule Rail.Git.Actions.SaveEnvFileTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  # Each project has a clone of its own: a .env in the shared test project's would reach other tests' checkouts.
  setup do
    projects =
      for {name, script} <- [scripted: "scripts/setup.sh", unscripted: nil, other: "scripts/setup.sh"], into: %{} do
        unique = System.unique_integer([:positive])
        clone = create_temp_git_repo(prefix: "rail_env_#{name}")

        {:ok, %Project{} = project} =
          Projects.create_project(system_scope(), %{
            name: "Env #{name}",
            github_repo: "example/env-#{name}-#{unique}",
            github_installation_id: 1,
            key: "env#{unique}",
            default_branch: "main",
            clone_path: clone,
            setup_script: script
          })

        {name, project}
      end

    # Each task's checkout, by the state it is in: set up, still waiting on its script, or cleaned up. Each stands in
    # for its sandbox's, beside the task's repository.
    checkouts =
      for {key, project_name, attrs} <- [
            {:set_up, :scripted, %{setup_finished_at: DateTime.utc_now()}},
            {:waiting, :scripted, %{}},
            {:cleaned_up, :scripted, %{setup_finished_at: DateTime.utc_now(), cleaned_up_at: DateTime.utc_now()}},
            {:unscripted, :unscripted, %{}},
            {:other, :other, %{setup_finished_at: DateTime.utc_now()}}
          ],
          into: %{} do
        %Project{id: project_id} = projects[project_name]
        branch = "env-#{key}-#{System.unique_integer([:positive])}"
        path = create_temp_git_repo(prefix: "rail_env_#{key}")
        File.mkdir_p!(path <> ".git")
        on_exit(fn -> File.rm_rf(path <> ".git") end)

        issue =
          Repo.insert!(
            Issue.changeset(%Issue{}, %{
              project_id: project_id,
              identifier: branch,
              title: branch,
              state: :todo
            })
          )

        %Task{}
        |> Task.changeset(
          Map.merge(
            %{issue_id: issue.id, stage: :engineer, branch_name: branch, checkout_path: path, scratch_path: path},
            attrs
          ),
          project_id
        )
        |> Repo.insert!()

        {key, path}
      end

    # Files cross to and from the sandbox as the runner's get and put channels carry them.
    stub(Tools, :get_sandbox_file, fn _task, path ->
      case File.read(path) do
        {:error, :enoent} -> {:error, :missing}
        read -> read
      end
    end)

    stub(Tools, :put_sandbox_files, fn _task, files -> Enum.each(files, &File.write!(&1.path, &1.data)) end)

    %{projects: projects, checkouts: checkouts}
  end

  test "a set-up checkout keeps its own lines and holds only the project's value for the project's variables", %{
    projects: %{scripted: project},
    checkouts: %{set_up: checkout}
  } do
    File.write!(Path.join(checkout, ".env"), """
    # >>> setup-checkout managed block (slot 1001) >>>
    WORKTREE_SLOT=1001
    PORT=4100
    # <<< setup-checkout managed block <<<

    # Mine
    export API_KEY=stale
    OWN=mine
    """)

    assert {:ok, %{written: 1, refused: []}} = Git.save_env_file(project, "API_KEY=new\nFOO=\"two words\"\n")

    written = """
    # >>> Rail: the project's .env, rewritten on every save >>>
    API_KEY=new
    FOO="two words"
    # <<< Rail: the project's .env <<<
    # >>> setup-checkout managed block (slot 1001) >>>
    WORKTREE_SLOT=1001
    PORT=4100
    # <<< setup-checkout managed block <<<

    # Mine
    OWN=mine
    """

    assert File.read!(Path.join(checkout, ".env")) == written
    assert File.read!(Path.join(project.clone_path, ".env")) == "API_KEY=new\nFOO=\"two words\"\n"

    assert {:ok, %{written: 1, refused: []}} = Git.save_env_file(project, "API_KEY=new\nFOO=\"two words\"\n")
    assert File.read!(Path.join(checkout, ".env")) == written

    assert {:ok, %{written: 1, refused: []}} = Git.save_env_file(project, "FOO=three\n")
    assert File.read!(Path.join(checkout, ".env")) =~ ~r/\A# >>> Rail[^\n]*\nFOO=three\n# <<< Rail/
    refute File.read!(Path.join(checkout, ".env")) =~ "API_KEY"
  end

  test "a block a setup script rerun moved below its own is replaced where it is, not written twice", %{
    projects: %{scripted: project},
    checkouts: %{set_up: checkout}
  } do
    File.write!(Path.join(checkout, ".env"), """
    PORT=4100
    # >>> Rail: the project's .env, rewritten on every save >>>
    FOO=old
    # <<< Rail: the project's .env <<<
    """)

    assert {:ok, %{written: 1, refused: []}} = Git.save_env_file(project, "FOO=new\n")

    assert File.read!(Path.join(checkout, ".env")) == """
           # >>> Rail: the project's .env, rewritten on every save >>>
           FOO=new
           # <<< Rail: the project's .env <<<
           PORT=4100
           """
  end

  test "only the project's set-up checkouts are written, and git never lists the file", %{
    projects: %{scripted: project, other: other},
    checkouts: checkouts
  } do
    File.write!(Path.join(checkouts.other, ".env"), "OTHER=1\n")

    assert {:ok, %{written: 1, refused: []}} = Git.save_env_file(project, "FOO=bar\n")

    assert File.read!(Path.join(checkouts.set_up, ".env")) =~ "\nFOO=bar\n"
    assert git!(checkouts.set_up, ["status", "--porcelain"]) == ""
    refute File.exists?(Path.join(checkouts.waiting, ".env"))
    refute File.exists?(Path.join(checkouts.cleaned_up, ".env"))
    assert File.read!(Path.join(checkouts.other, ".env")) == "OTHER=1\n"
    refute File.exists?(Path.join(other.clone_path, ".env"))
  end

  test "a checkout of a project with no setup script is set up as soon as it is made", %{
    projects: %{unscripted: project},
    checkouts: %{unscripted: checkout}
  } do
    assert {:ok, %{written: 1, refused: []}} = Git.save_env_file(project, "FOO=bar\n")
    assert File.read!(Path.join(checkout, ".env")) =~ "\nFOO=bar\n"
    assert File.read!(Path.join(checkout, ".git/info/exclude")) =~ ~r/\n\/\.env\n\z/
  end

  test "a task whose repository is gone is skipped", %{projects: %{scripted: project}, checkouts: checkouts} do
    File.rm_rf!(checkouts.set_up <> ".git")

    assert {:ok, %{written: 0, refused: []}} = Git.save_env_file(project, "FOO=bar\n")
  end

  test "a checkout whose .env cannot be read or written is named, and the others are still written", %{
    projects: %{scripted: project},
    checkouts: %{set_up: first}
  } do
    File.mkdir_p!(Path.join(first, ".env"))
    %Task{} = set_up = Repo.get_by!(Task, checkout_path: first)
    branch = "env-second-#{System.unique_integer([:positive])}"
    second = create_temp_git_repo(prefix: "rail_env_second")
    File.mkdir_p!(second <> ".git")
    on_exit(fn -> File.rm_rf(second <> ".git") end)

    issue =
      Repo.insert!(
        Issue.changeset(%Issue{}, %{
          project_id: project.id,
          identifier: branch,
          title: branch,
          state: :todo
        })
      )

    %Task{}
    |> Task.changeset(
      %{
        issue_id: issue.id,
        stage: :engineer,
        branch_name: branch,
        checkout_path: second,
        scratch_path: second,
        setup_finished_at: set_up.setup_finished_at
      },
      project.id
    )
    |> Repo.insert!()

    message = "#{first}/.env: :eisdir"

    assert {:ok, %{written: 1, refused: [{^first, ^message}]}} = Git.save_env_file(project, "FOO=bar\n")
    assert File.read!(Path.join(second, ".env")) =~ "\nFOO=bar\n"
  end

  test "a checkout whose exclude file cannot be read is refused, and gets no .env", %{
    projects: %{scripted: project},
    checkouts: %{set_up: checkout}
  } do
    exclude = Path.join(checkout, ".git/info/exclude")
    File.rm_rf!(exclude)
    File.mkdir_p!(exclude)
    message = "#{checkout}/.env: :eisdir"

    assert {:ok, %{written: 0, refused: [{^checkout, ^message}]}} = Git.save_env_file(project, "FOO=bar\n")
    refute File.exists?(Path.join(checkout, ".env"))
  end

  test "a checkout's exclude file keeps its lines and gains /.env once", %{
    projects: %{scripted: project},
    checkouts: %{set_up: checkout}
  } do
    exclude = Path.join(checkout, ".git/info/exclude")
    File.write!(exclude, "# mine\n*.log\n\n")

    assert {:ok, %{written: 1, refused: []}} = Git.save_env_file(project, "FOO=bar\n")
    assert {:ok, %{written: 1, refused: []}} = Git.save_env_file(project, "FOO=baz\n")
    assert File.read!(exclude) == "# mine\n*.log\n/.env\n"
  end

  test "a clone whose .env cannot be written writes no checkout", %{
    projects: %{scripted: project},
    checkouts: %{set_up: checkout}
  } do
    File.mkdir_p!(Path.join(project.clone_path, ".env"))
    File.write!(Path.join(checkout, ".env"), "OWN=mine\n")

    assert {:error, :eisdir} = Git.save_env_file(project, "FOO=bar\n")
    assert File.read!(Path.join(checkout, ".env")) == "OWN=mine\n"
  end

  # A sandbox that is not running is written nothing; one with no script gets the .env with its checkout on start.
  test "a task whose sandbox is not running is refused, unless its project has no setup script", %{
    projects: %{scripted: scripted, unscripted: unscripted},
    checkouts: %{set_up: set_up}
  } do
    stub(Tools, :get_sandbox_file, &call_original(Tools, :get_sandbox_file, [&1, &2]))

    assert {:ok, %{written: 0, refused: [{^set_up, "The task's sandbox is not running, so its .env was not written."}]}} =
             Git.save_env_file(scripted, "FOO=bar\n")

    assert {:ok, %{written: 1, refused: []}} = Git.save_env_file(unscripted, "FOO=bar\n")
  end
end
