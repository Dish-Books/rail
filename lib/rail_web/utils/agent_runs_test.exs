defmodule RailWeb.Utils.AgentRunsTest do
  use ExUnit.Case, async: true

  import RailWeb.Utils.AgentRuns

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Roles.Schemas.Role

  @qa %Role{id: "rol_qa", stage: :qa, name: "QA Engineer"}
  @review %Role{id: "rol_review", stage: :review, name: "Reviewer"}

  test "each platform of a stage is its own agent, web then iOS then Android, named by its platform" do
    runs = [
      %Run{id: "android", role: @qa, platform: :android, started_at: ~U[2026-12-07 22:59:39Z]},
      %Run{id: "web", role: @qa, platform: nil, started_at: ~U[2026-12-07 22:59:30Z]},
      %Run{id: "ios", role: @qa, platform: :ios, started_at: ~U[2026-12-07 22:59:34Z]}
    ]

    assert [
             %{key: "qa", name: "QA Engineer · Web", run: %Run{id: "web"}},
             %{key: "qa-ios", name: "QA Engineer · iOS", run: %Run{id: "ios"}},
             %{key: "qa-android", name: "QA Engineer · Android", run: %Run{id: "android"}}
           ] = agent_runs(runs, [:qa])
  end

  test "a stage with one run keeps its role's name, and stages come in the order asked" do
    runs = [
      %Run{id: "web", role: @qa, started_at: ~U[2026-12-07 22:59:30Z]},
      %Run{id: "review", role: @review, started_at: ~U[2026-12-07 22:59:31Z]}
    ]

    assert [%{key: "review", name: "Reviewer"}, %{key: "qa", name: "QA Engineer"}] =
             agent_runs(runs, [:review, :qa, :demo])
  end

  test "of two runs on one platform the one started last is the agent, and one not started yet counts from its row" do
    runs = [
      %Run{id: "old", role: @qa, platform: :ios, started_at: ~U[2026-12-07 22:59:30Z]},
      %Run{id: "new", role: @qa, platform: :ios, started_at: nil, inserted_at: ~U[2026-12-07 23:10:00Z]}
    ]

    assert [%{key: "qa-ios", name: "QA Engineer", run: %Run{id: "new"}}] = agent_runs(runs, [:qa])
  end
end
