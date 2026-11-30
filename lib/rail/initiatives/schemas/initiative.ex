defmodule Rail.Initiatives.Schemas.Initiative do
  @moduledoc "A named group of tickets across cycles and projects, with notes and update briefs."
  use Rail.Schema

  alias Rail.Initiatives.Schemas.InitiativeComment
  alias Rail.Initiatives.Schemas.InitiativeProject
  alias Rail.Issues.Schemas.Issue
  alias Rail.Projects.Schemas.Project

  @primary_key {:id, UXID, autogenerate: true, prefix: "ini"}
  schema "initiatives" do
    field :name, :string
    field :notes, :string, default: ""
    field :expected_on, :date
    # Set only by `list_initiatives/2` and `get_initiative/3`: Done tickets, and every ticket not Canceled.
    field :done_count, :integer, virtual: true, default: 0
    field :ticket_count, :integer, virtual: true, default: 0

    many_to_many :projects, Project, join_through: InitiativeProject, on_replace: :delete, preload_order: [asc: :key]
    has_many :issues, Issue, preload_order: [asc: :number]
    has_many :comments, InitiativeComment, preload_order: [desc: :inserted_at, desc: :id]

    timestamps()
  end

  def changeset(initiative, attrs) do
    initiative
    |> cast(attrs, [:name, :expected_on])
    |> cast(attrs, [:notes], empty_values: [nil])
    |> update_change(:name, &(&1 && String.trim(&1)))
    |> validate_required([:name])
    |> validate_length(:name, max: 200)
    |> unique_constraint(:name, name: :initiatives_name_index, message: "is already an initiative")
  end

  @doc "Sets the projects the initiative spans, at least one; with `projects` preloaded, those left out are dropped."
  def projects_changeset(initiative_or_changeset, projects) when is_list(projects) do
    initiative_or_changeset
    |> change()
    |> put_assoc(:projects, Enum.uniq_by(projects, & &1.id))
    |> validate_length(:projects, min: 1, message: "must include at least one project")
  end

  @doc "Done tickets as a whole percent of the counted ones, to the nearest; 100 only with all Done, 0 with none counted."
  def calculate_percent(%__MODULE__{ticket_count: 0}), do: 0
  def calculate_percent(%__MODULE__{done_count: total, ticket_count: total}), do: 100
  def calculate_percent(%__MODULE__{done_count: done, ticket_count: total}), do: min(round(done * 100 / total), 99)

  @doc "nil with no expected date, else `{:left, days}`, `:today` or `{:late, days}`."
  def calculate_due(%__MODULE__{expected_on: nil}, _today), do: nil

  def calculate_due(%__MODULE__{expected_on: %Date{} = on}, %Date{} = today) do
    case Date.diff(on, today) do
      0 -> :today
      days when days > 0 -> {:left, days}
      days -> {:late, -days}
    end
  end

  @doc ~s(The due date in words, such as "19 days left", "due today" or "1 day late"; nil with none.)
  def calculate_due_text(%__MODULE__{} = initiative, %Date{} = today) do
    case calculate_due(initiative, today) do
      :today -> "due today"
      {:left, 1} -> "1 day left"
      {:left, days} -> "#{days} days left"
      {:late, 1} -> "1 day late"
      {:late, days} -> "#{days} days late"
      nil -> nil
    end
  end
end
