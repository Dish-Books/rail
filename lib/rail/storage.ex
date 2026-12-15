defmodule Rail.Storage do
  @moduledoc """
  Rail's private bucket: the files people and agents make that are not rows, such as pictures and design pages. Rail's
  own disk is a cache that every deploy wipes, so anything kept past a deploy is a row or an object here.
  """

  use Rail.TracingDecorator

  alias Rail.Storage.Actions

  @decorate_all span()

  defdelegate put_object(key, content_type, body), to: Actions.PutObject
  defdelegate get_object(key), to: Actions.GetObject
  defdelegate delete_objects(prefix), to: Actions.DeleteObjects
end
