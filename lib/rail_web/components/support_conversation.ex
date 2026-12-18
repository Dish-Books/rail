defmodule RailWeb.Components.SupportConversation do
  @moduledoc """
  The middle pane of the Support page: an Intercom conversation, every message labeled by who sent it.
  """
  use RailWeb, :html

  alias Rail.Issues.Schemas.Issue
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Schemas.IntercomWorkspace
  alias Rail.Support.Schemas.Message

  @kinds %{
    customer: %{
      label: "Customer",
      tag: "bg-sky-100 dark:bg-sky-950 text-sky-800 dark:text-sky-200",
      avatar: "rounded-full bg-sky-600 text-white",
      box: "border-l-[3px] border-transparent"
    },
    teammate: %{
      label: "Teammate",
      tag: "bg-indigo-100 dark:bg-indigo-950 text-indigo-800 dark:text-indigo-200",
      avatar: "rounded-full bg-indigo-500 text-white",
      box: "border-l-[3px] border-indigo-500/60 bg-indigo-500/5"
    },
    bot: %{
      label: "BOT",
      tag: "bg-slate-200 dark:bg-slate-700 text-slate-600 dark:text-slate-300",
      avatar: "rounded-lg bg-blue-100 dark:bg-blue-900 text-blue-800 dark:text-blue-200",
      box: "border-l-[3px] border-transparent"
    },
    note: %{
      label: "Internal note",
      tag: "bg-slate-200 dark:bg-slate-700 text-slate-700 dark:text-slate-200",
      avatar: "rounded-full bg-indigo-500 text-white",
      box: "border border-dashed border-slate-400 dark:border-slate-500 bg-slate-100 dark:bg-slate-800/70"
    }
  }

  attr :conversation, Conversation, required: true
  attr :issues_link, :boolean, required: true

  def support_conversation(assigns) do
    conversation = assigns.conversation

    assigns =
      assigns
      |> assign(:inbox_url, IntercomWorkspace.inbox_url(conversation.intercom_workspace, conversation.external_id))
      |> assign(:count, length(conversation.messages))
      |> assign(:issues, Conversation.calculate_issues(conversation))
      |> assign(
        :entries,
        Enum.map(conversation.messages, fn message ->
          %{
            message: message,
            style: Map.fetch!(@kinds, message.kind),
            images: Enum.filter(message.attachments, &Message.image?/1),
            files: Enum.reject(message.attachments, &Message.image?/1)
          }
        end)
      )

    ~H"""
    <section
      id="support-conversation"
      data-qa="support-conversation"
      class="flex-1 flex flex-col min-h-0"
    >
      <div class="px-5 py-4 border-b border-slate-200 dark:border-slate-700">
        <div class="flex items-center gap-2 text-xs text-slate-500 dark:text-slate-400 min-w-0">
          <.project_badge project={@conversation.project} />
          <span class="truncate">
            <span class="font-semibold text-slate-700 dark:text-slate-300">
              {@conversation.customer_name || "Customer"}
            </span>
            <span :if={@conversation.customer_email}>· {@conversation.customer_email}</span>
          </span>
          <span class="shrink-0">· {@count} {if @count == 1, do: "message", else: "messages"}</span>
          <a
            href={@inbox_url}
            target="_blank"
            rel="noopener noreferrer"
            id="open-in-intercom"
            class="ml-auto shrink-0 inline-flex items-center gap-1 font-semibold text-blue-600 dark:text-blue-400 rounded focus-visible:outline-2 focus-visible:outline-blue-500"
          >
            <.icon name="pi-arrow-square-out" class="size-3.5" />Open in Intercom
          </a>
        </div>
        <h2
          id="support-conversation-title"
          class="mt-2 text-lg font-bold leading-snug break-words text-slate-900 dark:text-slate-100"
        >
          {Conversation.title_or_preview(@conversation)}
        </h2>
        <div
          :if={@issues != []}
          id="support-tickets"
          class="mt-3 flex flex-wrap items-center gap-2 max-h-[5.25rem] overflow-y-auto p-0.5"
        >
          <span class="mr-1 text-[11px] font-extrabold uppercase tracking-wider text-slate-500">Tickets</span>
          <.ticket_chip :for={issue <- @issues} issue={issue} link={@issues_link} />
        </div>
      </div>

      <div
        id="support-messages"
        data-run-id={@conversation.id}
        phx-hook="ChatAutoscroll"
        class="flex-1 min-h-0 overflow-y-auto px-3 py-3 space-y-1.5"
      >
        <div
          :for={entry <- @entries}
          id={"support-message-#{entry.message.id}"}
          data-qa="support-message"
          data-kind={entry.message.kind}
          class={["flex gap-2.5 rounded-lg pl-2 pr-2.5 py-2", entry.style.box]}
        >
          <span class={[
            "flex items-center justify-center h-7 w-7 shrink-0 text-[10px] font-semibold",
            entry.style.avatar
          ]}>
            <.icon :if={entry.message.kind == :bot} name="pi-robot" class="size-4" />
            <span :if={entry.message.kind != :bot}>{Message.initials(entry.message)}</span>
          </span>
          <div class="min-w-0 flex-1">
            <p class="text-[13px] text-slate-900 dark:text-slate-100 flex flex-wrap items-center gap-x-1.5 min-w-0">
              <span class="font-semibold break-all">{entry.message.author_name}</span>
              <span class={[
                "inline-flex items-center gap-1 px-1 rounded text-[10px] font-semibold",
                entry.style.tag
              ]}>
                <.icon :if={entry.message.kind == :note} name="pi-lock-simple" class="size-2.5" />{entry.style.label}
              </span>
              <.local_time
                id={"support-time-#{entry.message.id}"}
                at={entry.message.posted_at}
                class="text-xs text-slate-500 dark:text-slate-400"
              />
            </p>
            <p
              id={"support-text-#{entry.message.id}"}
              class="text-[13px] leading-relaxed text-slate-800 dark:text-slate-200 whitespace-pre-line break-words"
              phx-no-format
            >{entry.message.text}</p>
            <button
              :for={{file, index} <- Enum.with_index(entry.images)}
              type="button"
              id={"support-image-#{entry.message.id}-#{index}"}
              aria-label={"Enlarge #{file.name || "image"}"}
              phx-click="open_image"
              phx-value-message_id={entry.message.id}
              phx-value-index={index}
              class="mt-2 block w-fit max-w-full cursor-zoom-in rounded-lg focus-visible:outline-2 focus-visible:outline-blue-500"
            >
              <img
                src={file.url}
                alt={file.name}
                class="max-w-[300px] max-h-[300px] w-auto rounded-lg border border-slate-300 dark:border-slate-600 hover:border-blue-400 dark:hover:border-blue-500"
              />
            </button>
            <a
              :for={{file, index} <- Enum.with_index(entry.files)}
              href={file.url}
              target="_blank"
              rel="noopener noreferrer"
              id={"support-file-#{entry.message.id}-#{index}"}
              class="mt-2 mr-2 inline-flex max-w-full items-center gap-2 rounded-lg border border-slate-300 dark:border-slate-600 bg-slate-50 dark:bg-slate-800 px-2.5 py-1.5 text-[12px] text-slate-800 dark:text-slate-200 hover:border-slate-400 focus-visible:outline-2 focus-visible:outline-blue-500"
            >
              <.icon name="pi-paperclip" class="size-4 shrink-0" />
              <span class="font-medium truncate">{file.name || "Attachment"}</span>
              <span :if={file.size} class="shrink-0 text-slate-500">{max(div(file.size, 1024), 1)} KB</span>
              <.icon name="pi-download-simple" class="size-3.5 shrink-0 text-slate-400" />
            </a>
          </div>
        </div>
      </div>
    </section>
    """
  end

  attr :issue, Issue, required: true
  attr :link, :boolean, required: true

  defp ticket_chip(%{link: true} = assigns) do
    ~H"""
    <.link
      navigate={~p"/issues/#{@issue.identifier}"}
      id={"support-ticket-#{@issue.identifier}"}
      title={@issue.title}
      class="inline-flex items-center gap-1.5 min-w-0 max-w-full rounded-md border border-slate-200 dark:border-slate-700 bg-slate-50 dark:bg-slate-800/50 px-2 py-1 text-[12px] hover:border-slate-400 dark:hover:border-slate-500 hover:bg-slate-100 dark:hover:bg-slate-800 focus-visible:outline-2 focus-visible:outline-blue-500"
    >
      <.ticket_chip_body issue={@issue} />
    </.link>
    """
  end

  defp ticket_chip(assigns) do
    ~H"""
    <span
      id={"support-ticket-#{@issue.identifier}"}
      title={@issue.title}
      class="inline-flex items-center gap-1.5 min-w-0 max-w-full rounded-md border border-slate-200 dark:border-slate-700 bg-slate-50 dark:bg-slate-800/50 px-2 py-1 text-[12px]"
    >
      <.ticket_chip_body issue={@issue} />
    </span>
    """
  end

  defp ticket_chip_body(assigns) do
    ~H"""
    <span class="shrink-0 flex" aria-hidden="true"><.status_icon state={
      Issue.calculate_shown_state(@issue)
    } /></span>
    <span class="shrink-0 font-mono font-semibold text-slate-700 dark:text-slate-300">{@issue.identifier}</span>
    <span class={[
      "truncate min-w-0 max-w-[340px] max-xl:max-w-[200px]",
      if(Issue.finished_state?(@issue.state),
        do: "text-slate-500 dark:text-slate-400",
        else: "text-slate-800 dark:text-slate-200"
      )
    ]}>
      {@issue.title}
    </span>
    <span class="shrink-0 text-slate-500 dark:text-slate-400">· {Issue.state_label(@issue.state)}</span>
    """
  end
end
