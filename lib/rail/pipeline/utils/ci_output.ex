defmodule Rail.Pipeline.Utils.CiOutput do
  @moduledoc false

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @doc "`os_process`'s output as the plain text a person would have seen, read from its run's events."
  def ci_output(%OsProcess{id: id, run_id: run_id}) do
    %Run{id: run_id}
    |> Pipeline.list_run_events(os_process_id: id)
    |> Enum.map_join("\n", & &1.line)
    |> Tools.plain_text()
  end
end
