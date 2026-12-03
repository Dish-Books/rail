defmodule Rail.Initiatives.Actions.FindInitiative do
  @moduledoc "The initiative a person names the way an MCP tool takes it: a name rather than an id."
  alias Rail.Initiatives
  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Projects.Schemas.Project
  alias Rail.Scope

  @doc """
  Resolves `name` among the initiatives the scope can open, ignoring case and surrounding spaces. Option `:project`, a
  `%Project{}`, narrows to the ones spanning it, as for a ticket of it. Anything else is
  `{:error, {:invalid, :initiative, message}}` naming the ones there are.
  """
  def find_initiative(%Scope{} = scope, name, opts \\ []) when is_binary(name) do
    {initiatives, where} =
      case opts[:project] do
        %Project{id: project_id, key: key} ->
          {Initiatives.list_initiatives(scope, project_id: project_id, sort: :name), "in #{key}"}

        nil ->
          {Initiatives.list_initiatives(scope, sort: :name), "you can open"}
      end

    wanted = name |> String.trim() |> String.downcase()
    found = Enum.find(initiatives, &(String.downcase(&1.name) == wanted))

    cond do
      match?(%Initiative{}, found) -> {:ok, found}
      initiatives == [] -> {:error, {:invalid, :initiative, "names none: there are no initiatives #{where}"}}
      true -> {:error, {:invalid, :initiative, "is not one #{where}: " <> Enum.map_join(initiatives, ", ", & &1.name)}}
    end
  end
end
