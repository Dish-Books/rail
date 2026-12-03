defmodule Rail.Pipeline.Actions.SaveDesignOption do
  @moduledoc """
  Checks one option the designer saved and keeps it as a row, with its page and screenshot from the pod as objects:
  only once both exist, any number before a pick, only the picked one after.
  """

  import Ecto.Changeset
  import Ecto.Query
  import Rail.Pipeline.Utils.BroadcastPipelineChanged

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DesignOption
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Storage
  alias Rail.Tools

  @key ~r/\A[a-z0-9-]+\z/

  @doc """
  Saves the option in `attrs` on `task`, replacing one under the same key, and takes back a sent plan.
  Returns `{:ok, option}` as `read_design/1` reads it, `{:error, {:step_off, :design}}` when the task's workflow
  turned Design off, or `{:error, changeset}`.
  """
  def save_design_option(%Task{} = task, attrs) when is_map(attrs) do
    task = Repo.preload(task, :issue)

    if Issue.skips_step?(task.issue, :design),
      do: {:error, {:step_off, :design}},
      else: save(task, attrs)
  end

  defp save(%Task{} = task, attrs) do
    dir = Path.join(task.scratch_path, "design")
    key = attrs["key"] || attrs[:key]

    {html, screenshot} =
      if is_binary(key) and Regex.match?(@key, key),
        do: {fetch(task, Path.join(dir, "#{key}.html")), fetch(task, Path.join(dir, "#{key}.png"))},
        else: {nil, nil}

    result =
      Repo.transaction(fn ->
        Repo.one!(from t in Task, where: t.id == ^task.id, lock: "FOR UPDATE")

        options =
          Repo.all(from o in DesignOption, where: o.task_id == ^task.id and o.project_id == ^task.project_id)

        position = Enum.max(Enum.map(options, & &1.position), fn -> 0 end) + 1

        changeset =
          options
          |> Enum.find(%DesignOption{task_id: task.id, project_id: task.project_id, position: position}, &(&1.key == key))
          |> DesignOption.changeset(attrs)
          |> validate_built(dir, html, screenshot)
          |> validate_room(options)

        if changeset.valid? do
          :ok = Storage.put_object(DesignOption.object_key(task.id, key, :page), "text/html", html)
          :ok = Storage.put_object(DesignOption.object_key(task.id, key, :screenshot), "image/png", screenshot)
        end

        case Repo.insert_or_update(changeset) do
          {:ok, option} ->
            with %Round{ready_at: %DateTime{}, approved_at: nil} = round <- Pipeline.read_plan(task) do
              round |> Round.unsent_changeset() |> Repo.update!()
            end

            option.key

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
      end)

    with {:ok, key} <- result do
      Pipeline.broadcast_output_saved(task)
      broadcast_pipeline_changed(task)
      {:ok, Enum.find(Pipeline.read_design(task).options, &(&1.key == key))}
    end
  end

  defp fetch(%Task{} = task, path) do
    case Tools.get_sandbox_file(task, path) do
      {:ok, data} -> data
      {:error, _unwritten} -> nil
    end
  end

  defp validate_built(%Ecto.Changeset{valid?: false} = changeset, _dir, _html, _screenshot), do: changeset

  defp validate_built(changeset, _dir, html, screenshot) when is_binary(html) and is_binary(screenshot),
    do: DesignOption.built_changeset(changeset, html, screenshot)

  defp validate_built(changeset, dir, html, screenshot) do
    key = get_field(changeset, :key)

    [page: {"#{key}.html", html}, screenshot: {"#{key}.png", screenshot}]
    |> Enum.reject(fn {_field, {_file, data}} -> is_binary(data) end)
    |> Enum.reduce(changeset, fn {field, {file, nil}}, changeset ->
      add_error(changeset, field, "#{Path.join(dir, file)} does not exist yet; write it, then save the option")
    end)
  end

  defp validate_room(%Ecto.Changeset{valid?: false} = changeset, _options), do: changeset

  defp validate_room(changeset, options) do
    key = get_field(changeset, :key)

    case Enum.find(options, &is_struct(&1.picked_at, DateTime)) do
      %DesignOption{key: picked} when picked != key ->
        add_error(changeset, :key, "is not the picked option #{picked}, the only one that can be saved now")

      _open_or_picked ->
        changeset
    end
  end
end
