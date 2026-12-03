defmodule Rail.Pipeline.Schemas.DemoBeat do
  @moduledoc """
  One caption in a demo: the agent wrote the words, Rail the time. `recorded_ms` is where it was said on the take's
  clock, `video_ms` where it plays once encoded, and `at_ms` whichever of the two the panel shows.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task

  @ms_per_word 250
  @min_reading_ms 1_200
  @max_reading_ms 3_000

  @primary_key {:id, UXID, autogenerate: true, prefix: "dbt"}
  schema "demo_beats" do
    field :platform, Ecto.Enum, values: [:web, :ios, :android], default: :web
    field :recorded_ms, :integer
    field :video_ms, :integer
    field :at_ms, :integer, virtual: true
    field :text, :string
    field :criterion, :string

    belongs_to :task, Task

    timestamps()
  end

  @doc "Builds a changeset for a caption said at `recorded_ms`; the task and platform are set by the caller."
  def changeset(beat, attrs) do
    beat
    |> cast(attrs, [:recorded_ms, :text, :criterion])
    |> update_change(:text, &String.trim/1)
    |> update_change(:criterion, &String.trim/1)
    |> validate_required([:recorded_ms, :text])
    |> foreign_key_constraint(:task_id)
  end

  @doc """
  How long `beat` has to stay up to be read.
  """
  def reading_ms(%__MODULE__{text: text}) do
    text |> String.split() |> length() |> Kernel.*(@ms_per_word) |> max(@min_reading_ms) |> min(@max_reading_ms)
  end

  @doc """
  Where in the video a beat falls, as a person reads a clock.
  """
  def stamp(%__MODULE__{at_ms: at_ms}), do: stamp(at_ms)

  def stamp(at_ms) when is_integer(at_ms) do
    seconds = div(at_ms, 1000)

    "#{div(seconds, 60)}:#{seconds |> rem(60) |> to_string() |> String.pad_leading(2, "0")}"
  end
end
