defmodule RailWeb.Components.AsOfBar do
  @moduledoc """
  The bar over a document shown as it read when a comment was left, with the switch to What changed after and Latest.
  """
  use RailWeb, :html

  attr :what, :string, required: true, doc: ~s("The plan", "The ticket", "The next round's plan" or a stage's name)
  attr :comment, :map, required: true, doc: "the comment, with its user"
  attr :reader_id, :string, required: true
  attr :view, :string, required: true, values: ["read", "after"]
  attr :revision, :map, default: nil, doc: "`agent`, `at`, `removed` and `added` of the save after, or nil"
  attr :working, :string, default: nil, doc: "the agent working on the document while nothing revised it yet"
  attr :target, :any, required: true

  def as_of_bar(assigns) do
    ~H"""
    <div
      id="as-of-bar"
      data-qa="as_of_bar"
      class="mb-5 max-w-[1120px] flex flex-wrap items-center gap-x-3 gap-y-1.5 rounded-lg border border-slate-200 dark:border-slate-700 bg-slate-50 dark:bg-slate-800/40 px-4 py-2.5 text-[13px] text-slate-700 dark:text-slate-200"
    >
      <.icon
        name="pi-clock-counter-clockwise"
        class="size-4 shrink-0 text-slate-500 dark:text-slate-400"
      />
      <span id="as-of-what" class="min-w-0 flex-1 wrap-break-word">
        {@what} as it read at
        <.local_time id="as-of-at" at={@comment.inserted_at} class="font-semibold" />, when {who(
          @comment,
          @reader_id
        )} commented. Read-only.
      </span>
      <.segmented_control
        id="as-of-view"
        options={[{"read", "As it read"}, {"after", after_label(@revision)}]}
        disabled_values={if(@revision, do: [], else: ["after"])}
        selected={@view}
        event="as_of_view"
        value_name="view"
        target={@target}
        class="shrink-0"
        role="group"
        aria-label="View"
      />
      <.button id="as-of-latest" size="sm" phx-click="as_of_latest" phx-target={@target}>
        Latest<.icon name="pi-arrow-right" class="size-3.5" />
      </.button>
      <p
        :if={@view == "after" and @revision != nil}
        id="as-of-revision"
        class="basis-full pl-7 text-[12px] text-slate-500 dark:text-slate-400"
      >
        Revised by {@revision.agent} at
        <.local_time
          id="as-of-revised-at"
          at={@revision.at}
          class="font-semibold text-slate-700 dark:text-slate-200"
        /> · {lines(@revision.removed)} removed, {@revision.added} added
      </p>
      <p
        :if={@revision == nil and @working != nil}
        id="as-of-waiting"
        class="basis-full pl-7 inline-flex items-center gap-2 text-[12px] text-slate-500 dark:text-slate-400"
      >
        <span class="size-3 shrink-0 rounded-full border-2 border-slate-300 dark:border-slate-600 border-t-blue-500 motion-safe:animate-spin" />
        {@working} is working on the comments. Its next save shows here.
      </p>
    </div>
    """
  end

  defp after_label(nil), do: "Not revised since"
  defp after_label(_revision), do: "What changed after"

  defp who(%{user_id: id}, id), do: "you"
  defp who(%{user: user}, _reader_id), do: user.name || user.login

  defp lines(1), do: "1 line"
  defp lines(count), do: "#{count} lines"
end
