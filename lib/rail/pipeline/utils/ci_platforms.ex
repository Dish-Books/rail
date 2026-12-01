defmodule Rail.Pipeline.Utils.CiPlatforms do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  @doc """
  The platforms of `task` that run CI, in the order Rail shows them, each with the settings it runs with. Empty for a
  task none of whose platforms has a CI command.
  """
  def ci_platforms(%Task{} = task) do
    %Project{} = project = Repo.get!(Project, task.project_id)

    for platform <- Task.ordered_platforms(task),
        %{ci_command: "" <> _command} = settings <- [Project.platform_settings(project, platform)],
        String.trim(settings.ci_command) != "",
        do: settings
  end
end
