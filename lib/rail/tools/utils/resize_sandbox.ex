defmodule Rail.Tools.Utils.ResizeSandbox do
  @moduledoc false

  import Ecto.Query

  alias Rail.Repo
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  require Logger

  @doc """
  Resizes `sandbox`'s pod in place to what the commands running in it ask for together, when that differs from what
  it last asked for, and records what it asks for now. A pod with nothing running in it keeps what it has, and so does
  one the cluster will not resize, which the next try asks again. Returns `:ok`.
  """
  def resize_sandbox(%Sandbox{container_id: name} = sandbox) when is_binary(name) do
    with %{} = wanted <- wanted(sandbox),
         false <- same?(sandbox, wanted) do
      case KubeEngine.resize(sandbox, wanted) do
        :ok ->
          sandbox
          |> Sandbox.changeset(%{reserved_cpus: wanted.cpus, reserved_memory_gb: wanted.memory_gb})
          |> Repo.update!()

        {:error, reason} ->
          Logger.warning("Could not resize #{name}: #{KubeEngine.describe(reason)}")
      end
    end

    :ok
  end

  def resize_sandbox(%Sandbox{}), do: :ok

  defp wanted(%Sandbox{id: id}) do
    from(p in OsProcess,
      where: p.sandbox_id == ^id and p.status in [:starting, :running],
      select: {p.reserved_cpus, p.reserved_memory_gb}
    )
    |> Repo.all()
    |> case do
      [] ->
        nil

      running ->
        %{
          cpus: running |> Enum.map(fn {cpus, _gb} -> cpus || 1 end) |> Enum.sum(),
          memory_gb: running |> Enum.map(fn {_cpus, gb} -> gb || 4 end) |> Enum.sum()
        }
    end
  end

  defp same?(%Sandbox{reserved_cpus: cpus, reserved_memory_gb: gb}, wanted),
    do: is_number(cpus) and round(cpus * 1000) == round(wanted.cpus * 1000) and gb == wanted.memory_gb
end
