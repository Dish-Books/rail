defmodule RailWeb.Components.TaskPlatforms do
  @moduledoc """
  The platforms a task spans, each with where its CI stands, and a way for a person to add one its plan and its diff
  do not show.
  """
  use RailWeb, :html

  @names %{web: "Web", ios: "iOS", android: "Android"}
  @icons %{web: "pi-globe", ios: "pi-apple-logo", android: "pi-android-logo"}

  attr :platforms, :list, required: true, doc: "the task's platforms, in the order Rail shows them"
  attr :ci, :list, default: [], doc: "`%{platform:, state:}` for each platform that runs CI"
  attr :target, :any, default: nil

  def task_platforms(assigns) do
    ci = Map.new(assigns.ci, &{&1.platform, &1.state})

    assigns =
      assigns
      |> assign(:chips, for(platform <- assigns.platforms, do: %{platform: platform, ci: ci[platform]}))
      |> assign(:addable, Enum.reject([:web, :ios, :android], &(&1 in assigns.platforms)))

    ~H"""
    <div
      id="task-platforms"
      class="shrink-0 flex flex-wrap items-center gap-2 px-5 py-2 border-b border-slate-200 dark:border-slate-700 text-xs"
    >
      <span
        :for={chip <- @chips}
        id={"task-platform-#{chip.platform}"}
        class="inline-flex items-center gap-1 rounded-full bg-slate-100 dark:bg-slate-800 px-2 py-0.5 font-semibold text-slate-700 dark:text-slate-200"
      >
        <span class={[icon_class(chip.platform), "size-3.5"]} aria-hidden="true"></span>
        {name(chip.platform)}
        <span :if={chip.ci} class={["font-normal", tone(chip.ci)]}>· CI {said(chip.ci)}</span>
      </span>
      <button
        :for={platform <- @addable}
        type="button"
        id={"add-platform-#{platform}"}
        phx-click="add_platform"
        phx-value-platform={platform}
        phx-target={@target}
        class="rounded-full border border-dashed border-slate-300 dark:border-slate-600 px-2 py-0.5 text-slate-500 dark:text-slate-400 hover:text-slate-800 dark:hover:text-slate-100"
      >
        + {name(platform)}
      </button>
    </div>
    """
  end

  defp name(platform), do: Map.fetch!(@names, platform)
  defp icon_class(platform), do: Map.fetch!(@icons, platform)

  defp said(:passed), do: "passed"
  defp said(:failed), do: "failed"
  defp said(:running), do: "running"
  defp said(:pending), do: "pending"

  defp tone(:passed), do: "text-emerald-600 dark:text-emerald-400"
  defp tone(:failed), do: "text-red-600 dark:text-red-400"
  defp tone(_running_or_pending), do: "text-slate-500 dark:text-slate-400"
end
