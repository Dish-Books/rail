defmodule RailWeb.Components.DocumentChanges do
  @moduledoc """
  What changed between a document as a comment read it and the save after: removed and added lines, unchanged ones folded.
  """
  use RailWeb, :html

  attr :changes, :map, required: true, doc: "from `calculate_document_changes/2`"
  attr :doc, :atom, required: true, values: [:ticket, :plan, :fix_plan, :output]
  attr :placed, :map, required: true, doc: "the comment by its line's key, as `calculate_document_comments/2` places it"
  attr :target, :any, required: true

  def document_changes(assigns) do
    assigns = assign(assigns, :rows, Enum.flat_map(assigns.changes.rows, &unfold(&1, assigns.placed)))

    ~H"""
    <div id="what-changed" data-qa="what_changed" class="max-w-4xl space-y-0.5">
      <.row :for={row <- @rows} row={row} doc={@doc} placed={@placed} target={@target} />
    </div>
    """
  end

  defp unfold({:same, lines}, placed) do
    lines
    |> Enum.chunk_by(&Map.has_key?(placed, &1.key))
    |> Enum.flat_map(fn [line | _rest] = chunk ->
      if Map.has_key?(placed, line.key), do: Enum.map(chunk, &{:kept, &1}), else: [{:same, chunk}]
    end)
  end

  defp unfold(row, _placed), do: [row]

  attr :row, :any, required: true
  attr :doc, :atom, required: true
  attr :placed, :map, required: true
  attr :target, :any, required: true

  defp row(%{row: {:same, [first | _rest] = lines}} = assigns) do
    assigns = assigns |> assign(:lines, lines) |> assign(:id, "what-changed-same-#{first.key}")

    ~H"""
    <details id={@id} data-qa="what_changed_same" phx-mounted={JS.ignore_attributes(["open"])}>
      <summary class="flex items-center gap-2 pl-9 py-1 text-[12px] font-medium text-slate-500 dark:text-slate-400 hover:text-slate-900 dark:hover:text-slate-100 hover:bg-slate-100 dark:hover:bg-slate-800/50 cursor-pointer rounded-md focus-visible:outline-2 focus-visible:outline-blue-500">
        <.icon name="pi-arrows-out-line-vertical" class="size-3.5 shrink-0" />
        {length(@lines)} unchanged {if length(@lines) == 1, do: "line", else: "lines"}
      </summary>
      <.band :for={line <- @lines} line={line} mark={:same} doc={@doc} placed={%{}} target={@target} />
    </details>
    """
  end

  defp row(%{row: {mark, line}} = assigns) do
    assigns = assigns |> assign(:mark, mark) |> assign(:line, line)

    ~H"""
    <.band
      line={@line}
      mark={@mark}
      doc={@doc}
      placed={if(@mark == :added, do: %{}, else: @placed)}
      target={@target}
    />
    """
  end

  attr :line, :map, required: true
  attr :mark, :atom, required: true, values: [:removed, :added, :kept, :same]
  attr :doc, :atom, required: true
  attr :placed, :map, required: true
  attr :target, :any, required: true

  defp band(assigns) do
    assigns = assign(assigns, :layout, layout(assigns.line))

    ~H"""
    <div
      data-change={@mark}
      class={["flex items-start gap-2 border-l-2 px-3 py-1.5", style(@mark)]}
    >
      <span class={["w-4 shrink-0 font-mono text-[13px] leading-[1.6]", glyph_color(@mark)]}>
        <span aria-hidden="true">{glyph(@mark)}</span><span :if={label(@mark)} class="sr-only">{label(
          @mark
        )}</span>
      </span>
      <div class="min-w-0 flex-1">
        <.commentable_line
          :if={@layout != :plain}
          line={@line}
          layout={@layout}
          doc={@doc}
          placed={@placed}
          offered={false}
          framed={false}
          target={@target}
        />
        <.commentable_line
          :if={@layout == :plain}
          line={@line}
          doc={@doc}
          placed={@placed}
          offered={false}
          target={@target}
        >
          <p class="text-[15px] leading-relaxed text-slate-700 dark:text-slate-200 wrap-anywhere">
            {@line.text}
          </p>
        </.commentable_line>
      </div>
    </div>
    """
  end

  defp layout(%{kind: kind}) when kind in [:code, :signature, :source], do: :code
  defp layout(%{kind: :table_row, cells: [_cell | _rest]}), do: :table_row
  defp layout(%{html: html}) when is_binary(html), do: :text
  defp layout(_line), do: :plain

  defp style(:removed), do: "bg-rose-500/10 border-rose-500"
  defp style(:added), do: "bg-emerald-500/10 border-emerald-500"
  defp style(_same), do: "border-transparent"

  defp glyph_color(:removed), do: "text-rose-600 dark:text-rose-500"
  defp glyph_color(:added), do: "text-emerald-600 dark:text-emerald-500"
  defp glyph_color(_same), do: nil

  defp glyph(:removed), do: "−"
  defp glyph(:added), do: "+"
  defp glyph(_same), do: ""

  defp label(:removed), do: "Removed"
  defp label(:added), do: "Added"
  defp label(_same), do: nil
end
