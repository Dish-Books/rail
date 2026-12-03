defmodule Rail.Pipeline.Schemas.QaShot do
  @moduledoc """
  A picture `qa_shot` took on a task, kept as an object in Rail's bucket under the QA folder's path `file`, which is
  also where an agent's turn finds it.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task

  @primary_key {:id, UXID, autogenerate: true, prefix: "qsh"}
  schema "qa_shots" do
    field :file, :string

    belongs_to :task, Task

    timestamps()
  end
end
