defmodule RailWeb.Components.WorkingRun do
  @moduledoc "A run still at work on a task, by its role and state, in the place of a button it holds back."
  use RailWeb, :html

  import RailWeb.Utils.RunStateStyle, only: [run_state_style: 1]

  attr :id, :string, required: true
  attr :run, :any, required: true, doc: "a run in flight, with its role loaded"
  attr :class, :string, default: "text-sm"

  def working_run(assigns) do
    assigns = assign(assigns, :style, run_state_style(assigns.run))

    ~H"""
    <span
      id={@id}
      data-qa="working-run"
      class={[
        "shrink-0 inline-flex items-center gap-1.5 whitespace-nowrap font-semibold",
        @style.text_class,
        @class
      ]}
    >
      <.icon name={@style.icon} class="size-4" />{@run.role.name} {String.downcase(@style.pill_label)}
    </span>
    """
  end
end
