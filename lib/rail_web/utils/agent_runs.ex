defmodule RailWeb.Utils.AgentRuns do
  @moduledoc """
  A task's agents as a reader meets them. QA and the demo run once a platform, so one role can have a web, an iOS and
  an Android run going at once; each is its own agent here, named by its platform when its role has more than one.
  """

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Roles.Schemas.Role

  @platforms [:web, :ios, :android]
  @names %{web: "Web", ios: "iOS", android: "Android"}

  @doc """
  The latest run of each platform of each stage in `stages`, in that order and web, iOS, Android within a stage, as
  `%{key:, name:, run:}`. `key` is what the `agent` URL param names it: the stage, then the platform for iOS and
  Android. Requires each run's `role`.
  """
  def agent_runs(runs, stages) when is_list(runs) and is_list(stages) do
    for stage <- stages, agent <- stage_agents(runs, stage), do: agent
  end

  defp stage_agents(runs, stage) do
    latest =
      runs
      |> Enum.filter(&match?(%Run{role: %Role{stage: ^stage}}, &1))
      |> Enum.group_by(&(&1.platform || :web))
      |> Enum.map(fn {platform, platform_runs} -> {platform, latest(platform_runs)} end)
      |> Enum.sort_by(fn {platform, _run} -> Enum.find_index(@platforms, &(&1 == platform)) end)

    for {platform, run} <- latest,
        do: %{key: key(stage, platform), name: name(run, platform, length(latest)), run: run}
  end

  defp latest(runs), do: Enum.max_by(runs, &(&1.started_at || &1.inserted_at), DateTime)

  defp key(stage, :web), do: to_string(stage)
  defp key(stage, platform), do: "#{stage}-#{platform}"

  defp name(%Run{role: %Role{name: name}}, _platform, 1), do: name
  defp name(%Run{role: %Role{name: name}}, platform, _many), do: "#{name} · #{@names[platform]}"
end
