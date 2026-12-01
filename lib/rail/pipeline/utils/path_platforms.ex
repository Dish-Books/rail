defmodule Rail.Pipeline.Utils.PathPlatforms do
  @moduledoc false

  import Rail.Pipeline.Utils.MatchesGlob

  alias Rail.Projects.Schemas.PlatformPath
  alias Rail.Projects.Schemas.Project

  @doc """
  The platforms `paths` belong to on `project`, web first, then iOS, then Android: each path's is the first of the
  project's rules whose glob it matches, and web when none does.
  """
  def path_platforms(%Project{platform_paths: rules}, paths) when is_list(paths) do
    found =
      MapSet.new(paths, fn path ->
        case Enum.find(rules, &matches_glob?(path, &1.glob)) do
          %PlatformPath{platform: platform} -> platform
          nil -> :web
        end
      end)

    Enum.filter([:web, :ios, :android], &MapSet.member?(found, &1))
  end
end
