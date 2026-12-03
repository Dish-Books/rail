defmodule Rail.Projects.Schemas.PlatformPath do
  @moduledoc "One of a project's rules for which platform a repository path belongs to: the first that matches wins."
  use Rail.Schema

  embedded_schema do
    field :glob, :string
    field :platform, Ecto.Enum, values: [:web, :ios, :android]
  end

  def changeset(rule, attrs) do
    rule
    |> cast(attrs, [:glob, :platform])
    |> validate_required([:glob, :platform])
  end
end
