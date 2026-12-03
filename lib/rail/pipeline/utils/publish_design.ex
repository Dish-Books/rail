defmodule Rail.Pipeline.Utils.PublishDesign do
  @moduledoc """
  Connects a task's picked design to its issue: the issue links the option's page, where Rail serves it, and the
  ticket's description gets a design section that names the option and links the same page.
  """

  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.Task

  @doc """
  Queues `issue`'s link to the page of `task`'s picked `option` and returns the description section that points at it.
  """
  def publish_design(%Task{} = task, %Issue{} = issue, %{key: key, title: title} = option) do
    url = RailWeb.Endpoint.url() <> "/tasks/#{task.id}/design/#{key}"
    {:ok, _job} = Issues.link_url(issue, url, "Design: #{title}")

    String.trim("## Design: #{title}\n\n#{option.summary}") <> "\n\n[Open the design](#{url})"
  end
end
