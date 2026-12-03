defmodule Rail.Pipeline.Actions.AppendRunEvents do
  @moduledoc false

  alias Rail.Pipeline.Schemas.RunEvent
  alias Rail.Repo

  @doc """
  Appends a batch of lines one OS process wrote to its run's log, in order, and
  broadcasts them on the run's topic.

  `seq` is left to the database: it orders the run's whole log, and the process
  writing these is not the only writer appending to it. Returns the inserted
  entries; an empty batch writes and broadcasts nothing.

  A batch can hold more lines than one insert can carry, since Postgres takes
  at most 65,535 parameters a query, so it is written in chunks inside one
  transaction: the batch lands whole or not at all.

  A picture inside a line, such as a screenshot a tool returned or an image the
  Read tool opened, is written as `"omitted"` in place of its base64: the log is
  read whole each time a task opens, and nothing in Rail reads the picture back
  from it.
  """
  @chunk_size 5_000
  @encoded ~r/"(data|base64)":"[A-Za-z0-9+\/=]{200,}"/

  def append_run_events(_run_id, _os_process_id, []), do: []

  def append_run_events(run_id, os_process_id, lines) do
    now = DateTime.utc_now()

    entries =
      Enum.map(lines, fn line ->
        %{
          id: UXID.generate!(),
          run_id: run_id,
          os_process_id: os_process_id,
          line: omit_encoded(line),
          inserted_at: now,
          updated_at: now
        }
      end)

    {:ok, :ok} =
      Repo.transaction(fn ->
        entries
        |> Enum.chunk_every(@chunk_size)
        |> Enum.each(&Repo.insert_all(RunEvent, &1))
      end)

    Phoenix.PubSub.broadcast(Rail.PubSub, "run:#{run_id}", {:run_events, run_id, entries})
    entries
  end

  defp omit_encoded(line) do
    if String.contains?(line, [~s("data":"), ~s("base64":")]),
      do: Regex.replace(@encoded, line, ~s("\\1":"omitted")),
      else: line
  end
end
