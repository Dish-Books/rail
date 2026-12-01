defmodule RailWeb.Components.QaVerdicts do
  @moduledoc "Each platform's QA verdict on a task's round."
  use RailWeb, :html

  @names %{web: "Web", ios: "iOS", android: "Android"}

  attr :checklists, :list, required: true, doc: "`{platform, checklist}` for each platform QA checked, or nil"

  # How many checks passed, failed and are left on each platform, and the ones that failed.
  def qa_verdicts(assigns) do
    assigns =
      assign(
        assigns,
        :rows,
        for {platform, %{checks: checks}} <- assigns.checklists do
          %{
            platform: platform,
            counts: Enum.frequencies_by(checks, & &1.outcome),
            failed: for(%{outcome: :fail} = check <- checks, do: check)
          }
        end
      )

    ~H"""
    <div
      :if={@rows != []}
      id="qa-verdicts"
      class="shrink-0 px-5 py-3 border-b border-slate-200 dark:border-slate-700 space-y-1 text-xs"
    >
      <div :for={row <- @rows} id={"qa-verdict-#{row.platform}"}>
        <span class="font-semibold text-slate-800 dark:text-slate-100">QA on {name(row.platform)}:</span>
        <span class="text-slate-600 dark:text-slate-300">
          {Map.get(row.counts, :pass, 0)} passed, {Map.get(row.counts, :fail, 0)} failed, {Map.get(
            row.counts,
            :pending,
            0
          )} left
        </span>
        <span :for={check <- row.failed} class="block pl-3 text-red-600 dark:text-red-400">✕ {check.title}</span>
      </div>
    </div>
    """
  end

  defp name(platform), do: Map.fetch!(@names, platform)
end
