defmodule RailWeb.Components.DemoPlatforms do
  @moduledoc "Picks whose demo the Demo item plays, for a task with more than one platform."
  use RailWeb, :html

  @names %{web: "Web", ios: "iOS", android: "Android"}

  attr :platforms, :list, required: true
  attr :picked, :atom, default: nil, doc: "the platform whose demo shows, nil for web's"
  attr :target, :any, default: nil

  def demo_platforms(assigns) do
    ~H"""
    <div
      :if={length(@platforms) > 1}
      id="demo-platforms"
      class="shrink-0 flex items-center gap-2 px-5 py-2 border-b border-slate-200 dark:border-slate-700 text-xs"
    >
      <button
        :for={platform <- @platforms}
        type="button"
        id={"demo-platform-#{platform}"}
        phx-click="pick_demo_platform"
        phx-value-platform={platform}
        phx-target={@target}
        aria-pressed={to_string(platform == (@picked || :web))}
        class={[
          "rounded-full px-2 py-0.5 font-semibold",
          platform == (@picked || :web) &&
            "bg-slate-800 text-white dark:bg-slate-100 dark:text-slate-900",
          platform != (@picked || :web) && "text-slate-600 dark:text-slate-300"
        ]}
      >
        {name(platform)}
      </button>
    </div>
    """
  end

  defp name(platform), do: Map.fetch!(@names, platform)
end
