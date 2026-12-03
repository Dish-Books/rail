defmodule RailWeb.Components.DiffRow do
  @moduledoc """
  One row of a diff: a hunk header, a line, a gap between hunks, or the notice
  that stands in for a binary file.

  A file in the diff pane and a finding's excerpt draw the same rows, and those
  lines have to read identically wherever they are shown.
  """
  use RailWeb, :html

  attr :row, :map, required: true
  attr :expanded, :any, default: nil, doc: "the lines of a gap the reader opened"
  attr :target, :any, default: nil
  attr :commentable, :boolean, default: false, doc: "offers the reader a comment on a line"
  attr :gutter, :boolean, default: false, doc: "draws a line with a gutter beside it for a finding's bracket"
  attr :bracket, :atom, default: nil, doc: "the line's place in that bracket: `:start`, `:middle`, `:end` or `:only`"

  def diff_row(%{row: %{kind: :binary}} = assigns) do
    ~H"""
    <div
      data-qa="diff_binary_notice"
      class="h-9 px-4 flex items-center gap-2 text-slate-500 dark:text-slate-400"
    >
      <.icon name="pi-info" class="w-4 h-4 shrink-0" />
      <span class="text-xs italic">Binary file not shown</span>
    </div>
    """
  end

  def diff_row(%{row: %{kind: :hunk_header}} = assigns) do
    ~H"""
    <div
      data-qa="diff_hunk_header"
      class="h-7 w-full flex items-center whitespace-nowrap font-mono text-[11px] text-slate-500 dark:text-slate-400 select-none bg-slate-100 dark:bg-slate-800 border-y border-slate-200 dark:border-slate-700/50"
    >
      <span class="sticky left-0 px-4 bg-slate-100 dark:bg-slate-800">{@row.text}</span>
    </div>
    """
  end

  def diff_row(%{row: %{kind: :gap}, expanded: lines} = assigns) when is_list(lines) do
    assigns = assign(assigns, :lines, Enum.with_index(lines))

    ~H"""
    <.line
      :for={{line, offset} <- @lines}
      line={
        %{
          line_kind: :context,
          old_line: @row.old_start_line + offset,
          new_line: @row.start_line + offset,
          text: line.text,
          html: line.html
        }
      }
    />
    """
  end

  def diff_row(%{row: %{kind: :gap}} = assigns) do
    ~H"""
    <button
      type="button"
      phx-click="expand_gap"
      phx-target={@target}
      phx-value-path={@row.path}
      phx-value-gap_index={@row.gap_index}
      phx-value-start_line={@row.start_line}
      phx-value-end_line={@row.end_line}
      data-qa="diff_gap_row"
      class="w-full h-8 flex items-center gap-2 whitespace-nowrap bg-slate-50 dark:bg-slate-800/40 hover:bg-slate-100 dark:hover:bg-slate-800 text-slate-500 dark:text-slate-400 hover:text-slate-900 dark:hover:text-slate-100 cursor-pointer select-none"
    >
      <span class="w-[104px] shrink-0 flex justify-center">
        <span class="grid place-items-center size-5 rounded border border-slate-200 dark:border-slate-700">
          <.icon name="pi-arrows-down-up" class="size-3" />
        </span>
      </span>
      <span class="text-[11px] font-medium">Expand {@row.count} unchanged lines</span>
    </button>
    """
  end

  def diff_row(%{row: %{kind: :line}, gutter: true} = assigns) do
    ~H"""
    <div data-qa="diff_bracket_row" data-bracket={@bracket} class="diff-bracket-row">
      <span class="diff-bracket"><i></i></span>
      <.line line={@row} commentable={@commentable} />
    </div>
    """
  end

  def diff_row(%{row: %{kind: :line}} = assigns) do
    ~H"""
    <.line line={@row} commentable={@commentable} />
    """
  end

  attr :line, :map, required: true
  attr :commentable, :boolean, default: false

  defp line(assigns) do
    hang = hang(assigns.line.text)
    assigns = assign(assigns, :hang, if(hang == 4, do: [], else: [style: "--hang: #{hang}ch"]))

    ~H"""
    <div data-qa="diff_line_row" data-kind={@line.line_kind} class="diff-line">
      <div class="diff-num">{@line.old_line}</div>
      <div class="diff-num">{@line.new_line}</div>
      <div class="diff-glyph">
        {glyph(@line.line_kind)}<button
          :if={@commentable}
          data-qa="diff_comment_add"
          class="diff-comment-add"
        >+</button>
      </div>
      <div class="diff-code" {@hang}>
        <.code text={@line.text} html={Map.get(@line, :html)} />
      </div>
    </div>
    """
  end

  attr :text, :string, required: true
  attr :html, :string, default: nil

  defp code(assigns) do
    ~H"""
    <span :if={@html} class="diff-text">{raw(@html)}</span>
    <span :if={is_nil(@html)} class="diff-text">{@text}</span>
    """
  end

  defp hang(text) do
    hang = indent(text, 0) + 4

    if :binary.match(text, "\t") == :nomatch, do: hang, else: div(hang + 3, 4) * 4
  end

  defp indent(<<" ", rest::binary>>, columns), do: indent(rest, columns + 1)
  defp indent(<<"\t", rest::binary>>, columns), do: indent(rest, div(columns, 4) * 4 + 4)
  defp indent(_rest, columns), do: columns

  defp glyph(:added), do: "+"
  defp glyph(:deleted), do: "-"
  defp glyph(:context), do: " "
end
