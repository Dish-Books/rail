defmodule Rail.Pipeline.Schemas.DesignOption do
  @moduledoc """
  One option the designer saved on a task, with what its page shows, and when the human picked it. Its page and
  screenshot are objects in Rail's bucket, under `object_key/3`.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project

  @key ~r/\A[a-z0-9-]+\z/
  @max_rows 20

  @primary_key {:id, UXID, autogenerate: true, prefix: "dso"}
  schema "design_options" do
    field :key, :string
    field :position, :integer
    field :title, :string
    field :summary, :string
    field :good_at, {:array, :string}, default: []
    field :costs, {:array, :string}, default: []
    field :assumptions, :string, default: ""
    field :html_version, :string
    field :screenshot_version, :string
    field :web, :boolean, default: false
    field :rows, {:array, :map}, default: []
    field :picked_at, :utc_datetime_usec

    belongs_to :project, Project
    belongs_to :task, Task

    timestamps()
  end

  @doc "Builds a changeset for what the designer says about an option: its key, title, summary and tradeoffs."
  def changeset(option, attrs) do
    option
    |> cast(attrs, [:key, :title, :summary, :good_at, :costs, :assumptions])
    |> update_change(:title, &trim/1)
    |> update_change(:summary, &trim/1)
    |> update_change(:assumptions, &(trim(&1) || ""))
    |> update_change(:good_at, &phrases/1)
    |> update_change(:costs, &phrases/1)
    |> validate_required([:key, :title, :summary])
    |> validate_format(:key, @key, message: "must be lowercase letters, digits and dashes")
  end

  @doc "Puts what the option's `html` page shows and the versions of it and its `screenshot` on `changeset`."
  def built_changeset(changeset, html, screenshot) when is_binary(html) and is_binary(screenshot) do
    marks = marks(html)

    change(changeset,
      html_version: version(html),
      screenshot_version: version(screenshot),
      web: Enum.any?(marks, &(&1.screen == "web")),
      rows: rows(marks)
    )
  end

  @doc "The bucket key of `task_id`'s option `key`'s `:page` or `:screenshot`."
  def object_key(task_id, key, :page), do: "tasks/#{task_id}/design/#{key}.html"
  def object_key(task_id, key, :screenshot), do: "tasks/#{task_id}/design/#{key}.png"

  defp trim(text) when is_binary(text), do: String.trim(text)
  defp trim(nil), do: nil

  defp phrases(values) when is_list(values) do
    for value <- values, trimmed = String.trim(value), trimmed != "", do: trimmed
  end

  defp phrases(nil), do: []

  defp marks(html) do
    for element <- html |> Floki.parse_document!() |> Floki.filter_out("template") |> Floki.find("[data-screen]"),
        [screen] = Floki.attribute(element, "data-screen"),
        screen in ["ios", "android", "web"] do
      %{screen: screen, state: state(Floki.attribute(element, "data-state"))}
    end
  end

  defp state([name | _rest]) do
    case name |> String.replace_invalid() |> String.trim() |> String.slice(0, 120) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp state([]), do: nil

  defp rows(marks) do
    ios = Enum.filter(marks, &(&1.screen == "ios"))
    android = Enum.filter(marks, &(&1.screen == "android"))
    count = min(max(length(ios), length(android)), @max_rows)

    for n <- 1..count//1 do
      i = Enum.at(ios, n - 1)
      a = Enum.at(android, n - 1)
      %{"state" => (i && i.state) || (a && a.state), "ios" => i && "ios-#{n}", "android" => a && "android-#{n}"}
    end
  end

  defp version(data), do: :sha256 |> :crypto.hash(data) |> binary_part(0, 12) |> Base.url_encode64(padding: false)
end
