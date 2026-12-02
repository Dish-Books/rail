defmodule Rail.Pipeline.Actions.ReadDesign do
  @moduledoc """
  Reads the design options the designer saved on a task, and which one the human picked.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.DesignOption
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Returns `task`'s design as `%{options: options, picked: key | nil, picked_at: time | nil}`, or `nil` when no option
  is saved. Each option has the fields the designer saved, the page's and screenshot's versions, `:web`, `:rows`, its
  phone screens as `%{state:, ios:, android:}`, and `:html_path` and `:screenshot_path`, where they are in the pod.
  """
  def read_design(%Task{id: task_id, project_id: project_id, scratch_path: scratch_path}) do
    dir = Path.join(scratch_path, "design")

    options =
      Repo.all(
        from o in DesignOption,
          where: o.task_id == ^task_id and o.project_id == ^project_id,
          order_by: [o.position, o.id]
      )

    case options do
      [] ->
        nil

      options ->
        picked = Enum.find(options, &is_struct(&1.picked_at, DateTime))

        %{
          options: Enum.map(options, &option(&1, dir)),
          picked: picked && picked.key,
          picked_at: picked && picked.picked_at
        }
    end
  end

  defp option(%DesignOption{key: key} = option, dir) do
    %{
      key: key,
      title: option.title,
      summary: option.summary,
      good_at: option.good_at,
      costs: option.costs,
      assumptions: option.assumptions,
      html_version: option.html_version,
      screenshot_version: option.screenshot_version,
      web: option.web,
      rows: for(row <- option.rows, do: %{state: row["state"], ios: row["ios"], android: row["android"]}),
      html_path: Path.join(dir, "#{key}.html"),
      screenshot_path: Path.join(dir, "#{key}.png")
    }
  end
end
