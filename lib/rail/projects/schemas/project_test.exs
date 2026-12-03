defmodule Rail.Projects.Schemas.ProjectTest do
  use Rail.DataCase, async: true

  alias Rail.Projects.Schemas.PlatformSettings
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  test "changeset validates required fields" do
    changeset = Project.changeset(%Project{}, %{})

    assert %{
             name: ["can't be blank"],
             github_repo: ["can't be blank"],
             github_installation_id: ["can't be blank"],
             default_branch: ["can't be blank"],
             key: ["can't be blank"]
           } = errors_on(changeset)
  end

  test "a project's clone is Rail's cache of it, named by its id" do
    assert Project.clone_path(%Project{id: "prj_cached"}) == Path.join([Rail.cache_root(), "projects", "prj_cached"])
  end

  test "a project's .env is set on its own, never cast with its settings" do
    refute Ecto.Changeset.changed?(Project.changeset(%Project{}, %{env_file: "FOO=1\n"}), :env_file)
    assert Ecto.Changeset.get_change(Project.env_file_changeset(%Project{}, "FOO=1\n"), :env_file) == "FOO=1\n"
  end

  test "changeset validates default_branch cannot be blank" do
    changeset1 = Project.changeset(%Project{}, %{"default_branch" => ""})
    assert %{default_branch: ["can't be blank"]} = errors_on(changeset1)

    changeset2 = Project.changeset(%Project{}, %{default_branch: ""})
    assert %{default_branch: ["can't be blank"]} = errors_on(changeset2)

    changeset3 = Project.changeset(%Project{}, %{"default_branch" => nil})
    assert %{default_branch: ["can't be blank"]} = errors_on(changeset3)
  end

  test "changeset accepts valid attributes and sets defaults" do
    attrs = %{
      name: "Rail Project",
      github_repo: "example/rail-app",
      github_installation_id: 12_345,
      default_branch: "main",
      key: "RAIL"
    }

    changeset = Project.changeset(%Project{}, attrs)
    assert changeset.valid?
    assert get_field(changeset, :default_branch) == "main"
    assert get_field(changeset, :active) == true
    assert get_field(changeset, :ci_reserved_cpus) == 1
  end

  test "CI reserves at least one CPU" do
    changeset = Project.changeset(%Project{}, %{ci_reserved_cpus: 0})

    assert %{ci_reserved_cpus: ["must be at least 1 CPU"]} = errors_on(changeset)
  end

  test "a key is short and made of letters, digits, - and _" do
    changeset = Project.changeset(%Project{}, %{key: "foo#1"})
    assert %{key: ["use letters, digits, - and _"]} = errors_on(changeset)

    changeset = Project.changeset(%Project{}, %{key: String.duplicate("k", 21)})
    assert %{key: ["should be at most 20 character(s)"]} = errors_on(changeset)
  end

  test "the database refuses a project with no key" do
    assert_raise Postgrex.Error, ~r/null value in column "key"/, fn ->
      Repo.insert!(%Project{
        name: "No Team",
        github_repo: "example/no-team-#{System.unique_integer([:positive])}",
        github_installation_id: 1,
        default_branch: "main"
      })
    end
  end

  test "changeset enforces uniqueness on github_repo" do
    repo = "example/repo-#{System.unique_integer([:positive])}"

    base_attrs = %{
      name: "Project 1",
      github_repo: repo,
      github_installation_id: 99_001,
      default_branch: "main",
      key: "P1"
    }

    assert {:ok, %Project{github_repo: ^repo}} =
             %Project{}
             |> Project.changeset(base_attrs)
             |> Repo.insert()

    assert {:error, changeset} =
             %Project{}
             |> Project.changeset(%{base_attrs | name: "Project 2"})
             |> Repo.insert()

    assert %{github_repo: ["has already been taken"]} = errors_on(changeset)
  end

  test "each platform's settings: web's are the project's own, a mobile one's its embed or none" do
    project = %Project{
      setup_script: "bin/setup",
      ci_command: "mise run ci",
      ci_timeout_minutes: 30,
      ci_reserved_cpus: 2,
      ci_reserved_memory_gb: 4,
      platform_settings: [
        %PlatformSettings{platform: :ios, toolchain_command: "bin/ios", env: %{"A" => "1"}}
      ]
    }

    assert %{
             platform: :web,
             setup_script: "bin/setup",
             toolchain_command: nil,
             reserved_cpus: 2,
             reserved_memory_gb: 4,
             env: %{}
           } =
             Project.platform_settings(project, :web)

    assert %{
             platform: :ios,
             toolchain_command: "bin/ios",
             env: %{"A" => "1"},
             reserved_cpus: nil,
             reserved_memory_gb: nil
           } =
             Project.platform_settings(project, :ios)

    refute Map.has_key?(Project.platform_settings(project, :ios), :id)

    assert %{platform: :android, ci_command: nil, ci_timeout_minutes: 30, reserved_cpus: nil} =
             Project.platform_settings(project, :android)
  end

  test "the Mac's cache command is iOS's toolchain, then Android's, each once, and none without them" do
    settings = &%PlatformSettings{platform: &1, toolchain_command: &2}

    assert Project.mac_cache_command(%Project{platform_settings: []}) == nil
    assert Project.mac_cache_command(%Project{platform_settings: [settings.(:android, "")]}) == nil

    assert Project.mac_cache_command(%Project{platform_settings: [settings.(:android, "b"), settings.(:ios, "a")]}) ==
             "a && b"

    assert Project.mac_cache_command(%Project{platform_settings: [settings.(:android, "a"), settings.(:ios, "a")]}) ==
             "a"
  end

  test "a platform's settings are given once, and each path rule needs a glob and a platform" do
    changeset =
      Project.changeset(%Project{}, %{
        "platform_paths" => "mobile/ios/** ios\nlonely",
        "platform_settings" => [%{"platform" => "ios"}, %{"platform" => "ios"}]
      })

    assert %{platform_settings: ["has a platform twice"]} = errors_on(changeset)
    assert [%{valid?: true}, %{valid?: false}] = changeset.changes.platform_paths
  end
end
