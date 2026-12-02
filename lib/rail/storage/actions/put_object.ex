defmodule Rail.Storage.Actions.PutObject do
  @moduledoc false

  alias Rail.Storage.Clients.ObjectStorage

  @doc "Stores `body` under `key` as `content_type`. Returns `:ok` or `{:error, reason}`."
  def put_object(key, content_type, body), do: ObjectStorage.put_object(key, content_type, body)
end
