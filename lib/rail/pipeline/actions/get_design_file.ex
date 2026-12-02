defmodule Rail.Pipeline.Actions.GetDesignFile do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.DesignOption
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Storage

  @doc """
  The `:page` or `:screenshot` of `task`'s saved option `key`, as `{:ok, body}`, `{:error, :not_found}` when no option
  is saved under `key`, or the bucket's `{:error, reason}`.
  """
  def get_design_file(%Task{id: task_id, project_id: project_id}, key, kind)
      when is_binary(key) and kind in [:page, :screenshot] do
    saved? =
      Repo.exists?(from o in DesignOption, where: o.task_id == ^task_id and o.project_id == ^project_id and o.key == ^key)

    with true <- saved? || {:error, :not_found},
         {:ok, _content_type, body} <- Storage.get_object(DesignOption.object_key(task_id, key, kind)) do
      {:ok, body}
    end
  end
end
