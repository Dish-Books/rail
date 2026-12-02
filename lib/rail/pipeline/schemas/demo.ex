defmodule Rail.Pipeline.Schemas.Demo do
  @moduledoc """
  A task's demo on one platform: the write-up its recorder saved, the take's cuts and device clock, and `video`, the
  key of the encoded WebM in Rail's bucket. The next take replaces it, so a task has one demo a platform.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task

  @primary_key {:id, UXID, autogenerate: true, prefix: "dmo"}
  schema "demos" do
    field :platform, Ecto.Enum, values: [:web, :ios, :android], default: :web
    field :title, :string
    field :summary, :string
    field :not_shown, :string
    field :commit, :string
    field :cuts, {:array, :integer}, default: []
    field :take_started_at, :utc_datetime_usec
    field :video, :string

    belongs_to :task, Task

    timestamps()
  end

  @doc """
  Builds a changeset for the write-up a demo run saved.
  """
  def changeset(demo, attrs) do
    demo
    |> cast(attrs, [:title, :summary, :not_shown])
    |> update_change(:title, &String.trim/1)
    |> update_change(:summary, &String.trim/1)
    |> update_change(:not_shown, &String.trim/1)
    |> validate_required([:title, :summary])
  end
end
