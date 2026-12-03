defmodule Rail.Pipeline.Workers.DeleteObjects do
  @moduledoc """
  Deletes every object in Rail's bucket under each of a job's prefixes, such as a cleaned up task's `tasks/<id>/`, so
  a cleanup never waits on the bucket and a bucket that refuses is tried again.
  """
  use Oban.Worker, queue: :issues, max_attempts: 10

  alias Rail.Storage

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"prefixes" => prefixes}}) do
    Enum.reduce_while(prefixes, :ok, fn prefix, :ok ->
      case Storage.delete_objects(prefix) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
