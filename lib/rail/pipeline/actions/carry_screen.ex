defmodule Rail.Pipeline.Actions.CarryScreen do
  @moduledoc """
  Carries a screen state an earlier round shot into the task's current round as it is, for a state the round's
  change left alone, so the latest round's screens keep it without a retake. Its commit and time stay the picture's.
  """

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Stamps the newest shot of the state `key` on `task`, on `platform` for iOS's and Android's, with its current round. Returns `{:ok, screen}`, or
  `{:error, :not_found}` when no shot of it is left and `{:error, :current}` when this round already has it.
  """
  def carry_screen(%Task{} = task, key, platform \\ nil) do
    round =
      case Pipeline.read_plan(task) do
        %Round{number: number} -> number
        nil -> 0
      end

    case Enum.find(Pipeline.list_screens(task, all_rounds: true, platform: platform), &(&1.key == key)) do
      %Screen{round: ^round} ->
        {:error, :current}

      %Screen{} = screen ->
        {:ok, carried} = screen |> Ecto.Changeset.change(round: round) |> Repo.update()
        Pipeline.broadcast_output_saved(task)

        {:ok, carried}

      nil ->
        {:error, :not_found}
    end
  end
end
