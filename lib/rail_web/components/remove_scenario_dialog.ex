defmodule RailWeb.Components.RemoveScenarioDialog do
  @moduledoc """
  Asks before removing a test scenario that holds a note or pictures, which go with it.
  """
  use RailWeb, :html

  alias Rail.Issues.Schemas.TestingScenario

  attr :issue_id, :string, required: true
  attr :scenario, TestingScenario, required: true
  attr :number, :integer, required: true

  def remove_scenario_dialog(assigns) do
    assigns = assign(assigns, :loses, loses(assigns.scenario))

    ~H"""
    <div
      id="remove-scenario-backdrop"
      class="fixed inset-0 z-50 flex items-start justify-center bg-black/50 p-4 pt-24 overflow-y-auto"
      phx-window-keydown="close_remove_scenario"
      phx-key="Escape"
    >
      <div
        id="remove-scenario-dialog"
        role="dialog"
        aria-modal="true"
        aria-labelledby="remove-scenario-title"
        aria-describedby="remove-scenario-loses"
        class="w-[560px] max-w-full rounded-2xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700 p-6 shadow-2xl space-y-4 text-sm text-slate-900 dark:text-slate-100"
      >
        <div class="flex items-center justify-between gap-3 border-b border-slate-200 dark:border-slate-700 pb-3">
          <h2 id="remove-scenario-title" class="text-base font-semibold min-w-0 break-words">
            Remove scenario {@number}?
          </h2>
          <button
            type="button"
            id="remove-scenario-close"
            aria-label="Close"
            phx-click="close_remove_scenario"
            class="shrink-0 p-1 rounded-sm text-slate-500 dark:text-slate-400 hover:text-slate-900 dark:hover:text-slate-100 cursor-pointer focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500"
          >
            <.icon name="pi-x" class="size-[18px]" />
          </button>
        </div>
        <p id="remove-scenario-text" class="text-[13.5px] leading-snug break-words">
          {@scenario.title}
        </p>
        <p id="remove-scenario-loses" class="text-slate-600 dark:text-slate-300">
          {@loses} will be removed with it. They can't be brought back.
        </p>
        <div class="flex items-center justify-end gap-2 pt-1">
          <.button
            type="button"
            id="cancel-remove-scenario"
            phx-click="close_remove_scenario"
            phx-mounted={JS.focus()}
          >
            Cancel
          </.button>
          <.button
            type="button"
            id="confirm-remove-scenario"
            variant="danger_solid"
            phx-click="confirm_remove_scenario"
            phx-value-issue_id={@issue_id}
            phx-value-scenario_id={@scenario.id}
            data-no-repeat
          >
            <.icon name="pi-trash" class="size-4" />Remove scenario
          </.button>
        </div>
      </div>
    </div>
    """
  end

  defp loses(%TestingScenario{note: note, images: images}) do
    note = if is_binary(note) and String.trim(note) != "", do: ["note"], else: []
    count = length(images)
    pictures = if count == 0, do: [], else: ["#{count} #{if count == 1, do: "picture", else: "pictures"}"]
    "Its " <> Enum.join(note ++ pictures, " and ")
  end
end
