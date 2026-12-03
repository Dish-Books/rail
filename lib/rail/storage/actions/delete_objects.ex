defmodule Rail.Storage.Actions.DeleteObjects do
  @moduledoc false

  alias Rail.Storage.Clients.ObjectStorage

  @doc "Deletes every object under `prefix`, such as `tasks/<id>/`. Returns `:ok` or the first `{:error, reason}`."
  def delete_objects(prefix) when is_binary(prefix) and prefix != "" do
    with {:ok, keys} <- ObjectStorage.list_keys(prefix) do
      Enum.reduce_while(keys, :ok, fn key, :ok ->
        case ObjectStorage.delete_object(key) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end
end
