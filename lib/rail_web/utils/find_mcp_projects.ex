defmodule RailWeb.Utils.FindMcpProjects do
  @moduledoc """
  Reads the projects an MCP tool was given by key or name, such as the ones an initiative spans.
  """

  alias Rail.Projects

  @doc "Returns `{:ok, projects}` in the order given, or the first key that names no project the person can open."
  def find_mcp_projects(scope, keys) when is_list(keys) do
    keys
    |> Enum.reduce_while({:ok, []}, fn key, {:ok, found} ->
      case Projects.find_project(scope, key) do
        {:ok, project} -> {:cont, {:ok, [project | found]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> then(fn
      {:ok, found} -> {:ok, Enum.reverse(found)}
      {:error, reason} -> {:error, reason}
    end)
  end
end
