defmodule Rail.Pipeline.Utils.PrepareCheckout do
  @moduledoc """
  Gets a task's checkout ready to work in.
  """

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project

  @doc """
  Gets or creates `task`'s checkout. Returns `{:ok, task, checkout_path}`.
  """
  def prepare_checkout(%Project{} = project, %Task{} = task) do
    with {:ok, checkout_path} <- Git.get_or_create_checkout(project, task) do
      {:ok, task, checkout_path}
    end
  end
end
