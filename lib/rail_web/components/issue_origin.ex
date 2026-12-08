defmodule RailWeb.Components.IssueOrigin do
  @moduledoc "The issue sidebar's Origin section: how the ticket was opened, by whom, from what and when."
  use RailWeb, :html

  alias Rail.Issues.Schemas.Issue
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Triage.Schemas.Item
  alias Rail.Triage.Schemas.Thread
  alias Rail.Workflows.Schemas.Workflow

  attr :issue, Issue, required: true
  attr :triage_link, :boolean, default: false
  attr :learnings_link, :boolean, default: false

  def issue_origin(%{issue: %Issue{origin: :preexisting}} = assigns) do
    ~H"""
    <section id="issue-origin" data-origin="preexisting" class="space-y-3">
      <h2 class="text-xs font-medium text-slate-500 dark:text-slate-400">Origin</h2>
      <p id="issue-origin-source" class="flex items-center gap-2.5 text-slate-400 dark:text-slate-500">
        <.icon name="pi-question" class="h-4 w-4 shrink-0" />
        <span>Not recorded</span>
      </p>
    </section>
    """
  end

  def issue_origin(%{issue: %Issue{} = issue} = assigns) do
    %{icon: icon, lead: lead, label: label, href: href} = source(issue, assigns)

    assigns =
      assigns
      |> assign(:at, Calendar.strftime(issue.inserted_at, "%b %-d, %H:%M"))
      |> assign(:icon, icon)
      |> assign(:lead, lead)
      |> assign(:label, label)
      |> assign(:href, href)

    ~H"""
    <section id="issue-origin" data-origin={@issue.origin} class="space-y-3">
      <h2 class="text-xs font-medium text-slate-500 dark:text-slate-400">Origin</h2>
      <p id="issue-origin-source" class="flex items-start gap-2.5 text-slate-900 dark:text-slate-100">
        <.icon name={@icon} class="h-4 w-4 shrink-0 mt-0.5 text-slate-500 dark:text-slate-400" />
        <span class="min-w-0 [overflow-wrap:anywhere]" phx-no-format>{@lead}<.link
            :if={@href}
            navigate={@href}
            id="issue-origin-link"
            class="font-medium text-slate-700 dark:text-slate-200 underline decoration-slate-400 dark:decoration-slate-600 underline-offset-2 hover:decoration-slate-300 focus-visible:outline-2 focus-visible:outline-indigo-500 rounded"
          >{@label}</.link><span :if={!@href} id="issue-origin-label">{@label}</span></span>
      </p>
      <p
        :if={@issue.created_by_user}
        id="issue-origin-by"
        class="flex items-center gap-2.5 -ml-1 text-slate-900 dark:text-slate-100"
      >
        <.assignee user={@issue.created_by_user} />
        <span class="min-w-0 [overflow-wrap:anywhere]">
          {@issue.created_by_user.name || @issue.created_by_user.login}
        </span>
      </p>
      <p id="issue-origin-at" class="flex items-center gap-2.5 text-slate-500 dark:text-slate-400">
        <.icon name="pi-calendar-blank" class="h-4 w-4 shrink-0" />
        <span>{@at} UTC</span>
      </p>
    </section>
    """
  end

  defp source(%Issue{origin: :form}, _links),
    do: %{icon: "pi-pencil-simple", lead: "", label: "New issue form", href: nil}

  defp source(%Issue{origin: :mcp}, _links), do: %{icon: "pi-plugs-connected", lead: "", label: "MCP", href: nil}

  defp source(%Issue{origin: :triage, triage_item: %Item{thread: %Thread{} = thread}}, links) do
    forwarded = Thread.forwarded?(thread)

    %{
      icon: if(forwarded, do: "pi-headset", else: "pi-slack-logo"),
      lead: "",
      label: if(forwarded, do: "Intercom conversation", else: "Slack thread in #{Thread.source_label(thread)}"),
      href: if(links.triage_link, do: ~p"/triage/#{thread.id}")
    }
  end

  defp source(%Issue{origin: :workflow, workflow: %Workflow{} = workflow}, _links),
    do: %{icon: "pi-repeat", lead: "", label: "#{Workflow.name(workflow)} workflow", href: ~p"/settings/workflows"}

  defp source(%Issue{origin: :review, origin_issue: %Issue{} = reviewed}, _links),
    do: %{
      icon: "pi-seal-check",
      lead: "Review finding on ",
      label: reviewed.identifier,
      href: ~p"/issues/#{reviewed.identifier}"
    }

  defp source(%Issue{origin: :testing, origin_issue: %Issue{} = tested}, _links),
    do: %{icon: "pi-test-tube", lead: "Testing ", label: tested.identifier, href: ~p"/issues/#{tested.identifier}"}

  defp source(%Issue{origin: :curator, learning_proposal: %LearningProposal{learning_id: learning_id}}, links),
    do: %{
      icon: "pi-brain",
      lead: "Rail's curator, to promote ",
      label: "a rule",
      href: if(links.learnings_link, do: ~p"/learnings/#{learning_id}")
    }

  defp source(%Issue{origin: :triage}, _links), do: %{icon: "pi-chat-circle-text", lead: "", label: "Triage", href: nil}
  defp source(%Issue{origin: origin}, _links), do: %{icon: "pi-info", lead: "", label: origin_label(origin), href: nil}

  defp origin_label(:workflow), do: "Workflow"
  defp origin_label(:review), do: "Review finding"
  defp origin_label(:testing), do: "Testing"
  defp origin_label(:curator), do: "Rail's curator"
end
