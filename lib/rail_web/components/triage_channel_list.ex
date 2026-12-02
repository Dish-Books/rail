defmodule RailWeb.Components.TriageChannelList do
  @moduledoc """
  The Slack channels triage reads for a project, each with its bot and external switches. The page's own Save saves
  them.
  """
  use RailWeb, :html

  attr :options, :list, required: true
  attr :selection, :map, required: true
  attr :error, :string, default: nil

  def triage_channel_list(assigns) do
    ~H"""
    <.form
      for={%{}}
      as={:channels}
      id="slack-channels-form"
      phx-change="change_channels"
      class="space-y-3"
    >
      <p class="text-sm font-medium text-slate-900 dark:text-slate-100">Slack channels</p>
      <p
        :if={@options == []}
        id="slack-channels-empty"
        class="text-xs text-slate-500 dark:text-slate-400"
      >
        No channels to pick from. Add a Slack workspace in
        <.link navigate={~p"/settings/slack-workspaces"} class="text-indigo-600 hover:underline">
          Slack settings
        </.link>
        and invite its app to the channels triage should read.
      </p>
      <ul :if={@options != []} class="space-y-1.5">
        <li :for={channel <- @options} class="flex items-center gap-3 text-sm min-w-0">
          <input type="hidden" name={"channels[#{channel.id}][included]"} value="false" />
          <input
            type="checkbox"
            name={"channels[#{channel.id}][included]"}
            id={"slack-channel-#{channel.id}"}
            value="true"
            checked={Map.has_key?(@selection, channel.id)}
            class="h-4 w-4 rounded border-slate-200 dark:border-slate-700 text-indigo-600 focus:ring-indigo-500"
          />
          <label
            for={"slack-channel-#{channel.id}"}
            class="font-mono text-slate-900 dark:text-slate-100 truncate min-w-0"
          >
            #{channel.name}
          </label>
          <span
            :if={channel.unlisted}
            id={"slack-channel-unlisted-#{channel.id}"}
            class="shrink-0 text-xs text-amber-600 dark:text-amber-400"
          >
            Not listed by Slack
          </span>
          <span
            :if={Map.has_key?(@selection, channel.id)}
            class="ml-auto flex items-center gap-4 shrink-0"
          >
            <label class="inline-flex items-center gap-2 text-xs text-slate-600 dark:text-slate-300 cursor-pointer whitespace-nowrap">
              <input type="hidden" name={"channels[#{channel.id}][bot_triage_enabled]"} value="false" />
              <input
                type="checkbox"
                role="switch"
                name={"channels[#{channel.id}][bot_triage_enabled]"}
                id={"slack-channel-bots-#{channel.id}"}
                value="true"
                checked={@selection[channel.id].bot_triage_enabled}
                class="peer sr-only"
              />
              <span class="relative h-5 w-9 shrink-0 rounded-full bg-slate-300 dark:bg-slate-600 transition-colors peer-checked:bg-indigo-600 peer-focus-visible:outline-2 peer-focus-visible:outline-indigo-500 after:absolute after:top-0.5 after:left-0.5 after:size-4 after:rounded-full after:bg-white after:transition-transform peer-checked:after:translate-x-4"></span>
              Triage bot messages
            </label>
            <label class="inline-flex items-center gap-2 text-xs text-slate-600 dark:text-slate-300 cursor-pointer whitespace-nowrap">
              <input type="hidden" name={"channels[#{channel.id}][external]"} value="false" />
              <input
                type="checkbox"
                role="switch"
                name={"channels[#{channel.id}][external]"}
                id={"slack-channel-external-#{channel.id}"}
                value="true"
                checked={@selection[channel.id].external}
                class="peer sr-only"
              />
              <span class="relative h-5 w-9 shrink-0 rounded-full bg-slate-300 dark:bg-slate-600 transition-colors peer-checked:bg-indigo-600 peer-focus-visible:outline-2 peer-focus-visible:outline-indigo-500 after:absolute after:top-0.5 after:left-0.5 after:size-4 after:rounded-full after:bg-white after:transition-transform peer-checked:after:translate-x-4"></span>
              External
            </label>
          </span>
        </li>
      </ul>
      <p :if={map_size(@selection) > 0} class="text-xs text-slate-500 dark:text-slate-400">
        Triage bot messages is for channels where tools such as PostHog report issues. External is for channels shared with people outside the team: Rail never posts an issue link there.
      </p>
      <p :if={@error} id="slack-channels-error" class="text-xs text-red-600 dark:text-red-400">
        {@error}
      </p>
    </.form>
    """
  end
end
