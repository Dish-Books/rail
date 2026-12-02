defmodule RailWeb.Components.EnvFileTable do
  @moduledoc """
  A project's `.env` rows to edit on its page, each value hidden until shown, with the last save's result lines.
  The page's own Save saves them.
  """
  use RailWeb, :html

  attr :changeset, Ecto.Changeset, required: true
  attr :project_name, :string, required: true
  attr :saved, :string, default: nil
  attr :refused, :list, default: []

  def env_file_table(assigns) do
    assigns = assign(assigns, :show_empty, Ecto.Changeset.get_field(assigns.changeset, :variables) == [])

    ~H"""
    <.form
      :let={form}
      for={@changeset}
      as={:env_file}
      id="env-file-form"
      phx-change="validate_env_file"
      phx-submit="save"
      class="space-y-3"
    >
      <div
        :if={@show_empty}
        id="env-file-empty"
        class="rounded-xl border border-dashed border-slate-300 dark:border-slate-700 px-5 py-4 text-sm text-slate-500 dark:text-slate-400"
      >
        <p class="font-medium text-slate-700 dark:text-slate-300">No variables yet.</p>
        <p class="mt-1 break-words">
          Rail keeps them encrypted and writes them to the
          <code class="font-mono text-[13px] text-slate-700 dark:text-slate-300">.env</code>
          of every task checkout of {@project_name} once you save.
        </p>
      </div>

      <div
        :if={!@show_empty}
        class="rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 overflow-hidden"
      >
        <table class="w-full table-fixed text-sm">
          <thead>
            <tr class="text-left text-xs text-slate-500 dark:text-slate-400 bg-slate-100 dark:bg-slate-950/50">
              <th class="py-2 pl-4 pr-2 font-medium w-[36%]">Name</th>
              <th class="py-2 px-2 font-medium">Value</th>
              <th class="w-10"><span class="sr-only">Show</span></th>
              <th class="w-12"><span class="sr-only">Remove</span></th>
            </tr>
          </thead>
          <tbody>
            <.inputs_for :let={variable} field={form[:variables]} skip_hidden>
              <tr
                id={"env-row-#{variable[:id].value}"}
                class="border-t border-slate-200 dark:border-slate-700 align-top"
              >
                <td class="py-2 pl-4 pr-2">
                  <input type="hidden" name={variable[:id].name} value={variable[:id].value} />
                  <input type="hidden" name="env_file[variables_sort][]" value={variable.index} />
                  <input
                    type="text"
                    id={"env-name-#{variable[:id].value}"}
                    name={variable[:name].name}
                    value={variable[:name].value}
                    placeholder="NAME"
                    aria-label="Name"
                    aria-invalid={to_string(name_error(variable, @changeset) != nil)}
                    aria-describedby={
                      name_error(variable, @changeset) && "env-name-error-#{variable[:id].value}"
                    }
                    autocomplete="off"
                    spellcheck="false"
                    class={[
                      "block w-full min-w-0 rounded-md border bg-white dark:bg-slate-800 px-2.5 py-1.5 font-mono text-[12.5px] focus:outline-none focus:ring-2 focus:ring-indigo-500 text-sky-700 dark:text-sky-300 placeholder:text-slate-500",
                      name_error(variable, @changeset) && "border-red-500 dark:border-red-500/80",
                      !name_error(variable, @changeset) && "border-slate-200 dark:border-slate-700"
                    ]}
                  />
                  <p
                    :if={name_error(variable, @changeset)}
                    id={"env-name-error-#{variable[:id].value}"}
                    class="mt-1 text-xs text-red-600 dark:text-red-400 break-words"
                  >
                    {name_error(variable, @changeset)}
                  </p>
                </td>
                <td class="py-2 px-2">
                  <input
                    type="password"
                    id={"env-value-#{variable[:id].value}"}
                    name={variable[:value].name}
                    value={variable[:value].value}
                    placeholder="value"
                    aria-label={labelled("Value of", variable[:name].value)}
                    autocomplete="off"
                    spellcheck="false"
                    class="block w-full min-w-0 rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-800 px-2.5 py-1.5 font-mono text-[12.5px] focus:outline-none focus:ring-2 focus:ring-indigo-500 placeholder:text-slate-500"
                  />
                </td>
                <td class="py-2 pr-1">
                  <button
                    type="button"
                    id={"env-show-#{variable[:id].value}"}
                    aria-label="Show value"
                    aria-pressed="false"
                    phx-click={
                      JS.toggle_attribute({"type", "text", "password"},
                        to: "#env-value-#{variable[:id].value}"
                      )
                      |> JS.toggle_attribute({"aria-pressed", "true", "false"})
                      |> JS.toggle_attribute({"aria-label", "Hide value", "Show value"})
                      |> JS.toggle_class("hidden",
                        to: "#env-eye-#{variable[:id].value}, #env-eye-slash-#{variable[:id].value}"
                      )
                    }
                    class="h-8 w-8 rounded-md flex items-center justify-center text-slate-400 hover:bg-slate-200 dark:hover:bg-slate-700 focus-visible:outline-2 focus-visible:outline-indigo-500 cursor-pointer"
                  >
                    <.icon id={"env-eye-#{variable[:id].value}"} name="pi-eye" class="size-4" />
                    <.icon
                      id={"env-eye-slash-#{variable[:id].value}"}
                      name="pi-eye-slash"
                      class="size-4 hidden"
                    />
                  </button>
                </td>
                <td class="py-2 pr-3">
                  <label class="h-8 w-8 rounded-md flex items-center justify-center text-slate-400 hover:text-red-500 dark:hover:text-red-400 hover:bg-slate-200 dark:hover:bg-slate-700 has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-indigo-500 cursor-pointer">
                    <input
                      type="checkbox"
                      id={"env-remove-#{variable[:id].value}"}
                      name="env_file[variables_drop][]"
                      value={variable.index}
                      aria-label={labelled("Remove", variable[:name].value)}
                      class="sr-only"
                    />
                    <.icon name="pi-trash" class="size-4" />
                  </label>
                </td>
              </tr>
            </.inputs_for>
          </tbody>
        </table>
      </div>
      <input type="hidden" name="env_file[variables_drop][]" />

      <button
        type="button"
        id="add-env-variable"
        name="env_file[variables_sort][]"
        value="new"
        phx-click={JS.dispatch("change")}
        class="inline-flex items-center gap-1.5 rounded-md px-2 py-1 text-sm font-semibold text-indigo-600 dark:text-indigo-400 hover:bg-slate-100 dark:hover:bg-slate-700 focus-visible:outline-2 focus-visible:outline-indigo-500 cursor-pointer"
      >
        <.icon name="pi-plus" class="size-4" />Add variable
      </button>
      <p class="text-xs text-slate-500 dark:text-slate-400">
        Kept encrypted in Rail and saved into every task checkout of this project, and into each new checkout once it
        is set up.
        A variable here replaces a checkout's own line for the same name.
        Git ignores the file.
      </p>
      <p
        :if={@saved}
        id="env-file-saved"
        class="text-xs text-emerald-600 dark:text-emerald-400 inline-flex items-center gap-1"
      >
        <.icon name="pi-check-bold" class="size-3.5" />{@saved}
      </p>
      <p
        :for={{{path, message}, index} <- Enum.with_index(@refused)}
        id={"env-file-refused-#{index}"}
        class="text-xs text-red-600 dark:text-red-400 flex items-start gap-1.5"
      >
        <.icon name="pi-warning-circle" class="size-3.5 mt-0.5" />
        <span class="break-all">Not written to {path}: {message}.</span>
      </p>
    </.form>
    """
  end

  defp name_error(variable, %Ecto.Changeset{action: action}) do
    with true <- action == :save or Phoenix.Component.used_input?(variable[:name]),
         [{message, _opts} | _others] <- variable[:name].errors do
      message
    else
      _untouched_or_valid -> nil
    end
  end

  defp labelled(prefix, name) when name in [nil, ""], do: String.replace_suffix(prefix, " of", "")
  defp labelled(prefix, name), do: "#{prefix} #{name}"
end
