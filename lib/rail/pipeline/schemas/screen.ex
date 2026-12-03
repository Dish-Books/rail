defmodule Rail.Pipeline.Schemas.Screen do
  @moduledoc """
  One screen state QA shot on a task, by its latest picture: the picture is an object in Rail's bucket under the task's
  QA folder's path, `file`, which is also where an agent's turn finds it.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task

  @key ~r/\A[a-z0-9][a-z0-9-]{0,59}\z/

  @primary_key {:id, UXID, autogenerate: true, prefix: "scn"}
  schema "screens" do
    field :platform, Ecto.Enum, values: [:web, :ios, :android], default: :web
    field :key, :string
    field :label, :string
    field :file, :string
    field :browser, :string
    field :commit, :string
    field :taken_at, :utc_datetime_usec
    field :round, :integer, default: 0
    field :findings, {:array, :map}, virtual: true, default: []

    belongs_to :task, Task

    timestamps()
  end

  @doc "Builds a changeset for a shot of the state `key`; the task is set by the caller."
  def changeset(screen, attrs) do
    screen
    |> cast(attrs, [:platform, :key, :label, :file, :browser, :commit, :taken_at, :round])
    |> validate_required([:platform, :key, :label, :file, :taken_at, :round])
    |> validate_format(:key, @key)
    |> foreign_key_constraint(:task_id)
  end
end
