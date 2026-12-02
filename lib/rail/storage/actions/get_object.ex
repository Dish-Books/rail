defmodule Rail.Storage.Actions.GetObject do
  @moduledoc false

  alias Rail.Storage.Clients.ObjectStorage

  @doc "The object under `key`, as `{:ok, content_type, body}`, `{:error, :not_found}` or `{:error, reason}`."
  def get_object(key), do: ObjectStorage.get_object(key)
end
