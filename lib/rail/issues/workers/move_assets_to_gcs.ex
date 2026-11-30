defmodule Rail.Issues.Workers.MoveAssetsToGcs do
  @moduledoc """
  Copies every file still only in Rail's old R2 bucket to GCS, an hour at a time, for as long as R2 is configured.
  Once a run finds nothing left to copy, R2's settings can go from Rail's environment, and this does nothing.
  """
  use Oban.Worker, queue: :issues, max_attempts: 1, unique: [period: 3_600]

  alias Rail.Issues.Clients.Gcs
  alias Rail.Issues.Clients.R2

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if R2.configured?(), do: move(nil, 0), else: :ok
  end

  defp move(continuation, moved) do
    with {:ok, keys, next} <- R2.list_objects(continuation),
         {:ok, count} <- copy(keys, moved) do
      if next, do: move(next, count), else: done(count)
    end
  end

  defp copy(keys, moved) do
    Enum.reduce_while(keys, {:ok, moved}, fn key, {:ok, count} ->
      with {:ok, false} <- Gcs.object_exists?(key),
           {:ok, content_type, body} <- R2.get_object(key),
           :ok <- Gcs.put_object(key, content_type, body) do
        {:cont, {:ok, count + 1}}
      else
        {:ok, true} -> {:cont, {:ok, count}}
        {:error, reason} -> {:halt, {:error, {key, reason}}}
      end
    end)
  end

  defp done(count) do
    Logger.info("Moved #{count} file(s) from R2 to GCS; R2 holds nothing GCS lacks.")
    :ok
  end
end
