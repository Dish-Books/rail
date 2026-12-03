defmodule RailWeb.Components.CommentBox do
  @moduledoc """
  The box a comment is written in, on a diff line, an element of a design or a line of the ticket or plan: Cancel, Escape or Save comment
  closes it, and only its author sees what it saves until they send it.

  Given an `upload`, the box takes pictures too, pasted, dropped or attached, which sit above the text until saved
  with it, and a comment can be pictures alone.

  A reconnect starts its component over, which closes the box. One given `reopen`, the event that opens it and
  its values, is opened again on the same line with what was typed in it.
  """
  use RailWeb, :html

  attr :id, :string, required: true, doc: "the form's id; mounting a new one takes the focus"
  attr :body_id, :string, required: true
  attr :qa, :string, required: true, doc: "prefixes the form's, the body's and the buttons' data-qa"
  attr :label, :string, required: true, doc: "what the comment is on, for the body's label"
  attr :body, :string, default: nil
  attr :submit, :string, required: true
  attr :change, :string, required: true
  attr :cancel, :string, required: true
  attr :target, :any, required: true

  attr :reopen, :map,
    default: nil,
    doc: "the event that opens this box, as `%{event: name, value: params}`, sent again after a reconnect closes it"

  attr :upload, :any, default: nil, doc: "the host's picture upload; without one the box takes words only"
  attr :image_error, :string, default: nil, doc: "why a picture was not added to the box"
  attr :remove_image, :string, default: nil, doc: "the event a waiting picture's remove button sends, with its `ref`"
  attr :class, :any, default: "max-w-[760px] shadow-xs"
  attr :narrow, :boolean, default: false, doc: "puts the hint on a line of its own, for a box in a narrow column"
  attr :rest, :global

  slot :heading

  def comment_box(assigns) do
    ~H"""
    <form
      id={@id}
      data-qa={"#{@qa}_form"}
      phx-submit={@submit}
      phx-change={@change}
      phx-target={@target}
      phx-hook="CommentBox"
      data-reopen={@reopen && Jason.encode!(@reopen)}
      class={[
        "rounded-lg border border-slate-300 dark:border-slate-600 bg-white dark:bg-slate-900 p-2",
        @class
      ]}
      {@rest}
    >
      {render_slot(@heading)}
      <div
        :if={@upload && @upload.entries != []}
        id={"#{@id}-attachments"}
        data-qa={"#{@qa}_attachments"}
        class="flex flex-wrap gap-2 pb-2"
      >
        <.image_chip
          :for={entry <- @upload.entries}
          id={"#{@id}-attachment-#{entry.ref}"}
          name={entry.client_name}
          entry={entry}
          busy={entry.progress > 0 and not entry.done?}
          removable={@remove_image != nil}
          phx-click={@remove_image}
          phx-value-ref={entry.ref}
          phx-target={@target}
        />
      </div>
      <textarea
        id={@body_id}
        name="body"
        data-qa={"#{@qa}_body"}
        aria-label={"Comment on #{@label}"}
        phx-mounted={JS.focus()}
        phx-keydown={@cancel}
        phx-key="Escape"
        phx-target={@target}
        phx-debounce="300"
        phx-hook={@upload && "ImagePaste"}
        data-upload-name={@upload && @upload.name}
        phx-drop-target={@upload && @upload.ref}
        phx-no-format
        class="block w-full min-h-[52px] resize-y px-3 py-2 text-sm leading-[18px] rounded-lg border border-slate-300 dark:border-slate-600 bg-white dark:bg-slate-900 text-slate-900 dark:text-slate-100 focus:outline-none focus:border-blue-600 dark:focus:border-blue-500 focus:ring-1 focus:ring-blue-600 dark:focus:ring-blue-500"
      >{@body}</textarea>

      <p
        :if={@image_error}
        id={"#{@id}-image-error"}
        role="alert"
        class="mt-1.5 flex items-start gap-2 text-xs text-red-700 dark:text-red-300"
      >
        <.icon name="pi-warning-circle" class="size-4 shrink-0 text-red-600 dark:text-red-400" />
        <span class="min-w-0 break-words">{@image_error}</span>
      </p>
      <div class={["mt-1.5 flex items-center gap-2", @narrow && "flex-wrap"]}>
        <span class={[
          "pl-1 min-w-0 truncate text-[11px] text-slate-500 dark:text-slate-400",
          @narrow && "basis-full"
        ]}>
          Only you see this until you send it.
        </span>
        <label
          :if={@upload}
          id={"#{@id}-attach"}
          data-qa={"#{@qa}_attach"}
          title="Attach pictures"
          class="ml-auto shrink-0 inline-flex items-center justify-center size-7 rounded-lg text-slate-500 dark:text-slate-400 hover:bg-slate-100 dark:hover:bg-slate-800 cursor-pointer focus-within:ring-1 focus-within:ring-blue-600"
        >
          <.live_file_input upload={@upload} class="sr-only" />
          <span class="sr-only">Attach pictures</span>
          <.icon name="pi-image" class="size-4" />
        </label>
        <button
          type="button"
          phx-click={@cancel}
          phx-target={@target}
          data-qa={"#{@qa}_cancel"}
          class={[
            "shrink-0 whitespace-nowrap px-3 py-1.5 rounded-lg text-xs font-semibold text-slate-500 dark:text-slate-400 hover:bg-slate-100 dark:hover:bg-slate-800 cursor-pointer",
            !@upload && "ml-auto"
          ]}
        >
          Cancel
        </button>
        <button
          type="submit"
          data-qa={"#{@qa}_save"}
          class="shrink-0 whitespace-nowrap inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg text-xs font-semibold bg-blue-600 dark:bg-blue-500 text-white hover:opacity-90 shadow-xs cursor-pointer"
        >
          <.icon name="pi-check" class="size-4" />Save comment
        </button>
      </div>
    </form>
    """
  end
end
