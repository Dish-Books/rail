defmodule Rail.Tools.Actions.GetWaitingProcess do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Repo
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  The process `run` waits on before it can start: a turn held for an account that is signed out. Returns
  `{:ok, %{os_process: os_process}}`, or `{:error, :not_waiting}`.
  """
  def get_waiting_process(%Run{id: run_id}) do
    case Repo.one(
           from p in OsProcess,
             where: p.run_id == ^run_id and p.status == :waiting_for_resources,
             order_by: [desc: p.queued_at],
             limit: 1
         ) do
      %OsProcess{} = os_process -> {:ok, %{os_process: os_process}}
      nil -> {:error, :not_waiting}
    end
  end
end
