defmodule RailTest.DesignHelpers do
  @moduledoc """
  Arranges the design options a task's designer saved, as the rows Rail keeps them in.
  """

  import RailTest.BucketHelpers

  alias Rail.Pipeline.Schemas.DesignOption
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Saves `options` on `task` in order, each a map of a `key`, `title`, `summary` and any other field the designer
  saves, with its page as `html` and its screenshot as `png` when they matter. `picked:` names the option the human
  picked, `picked_at:` when, and `bucket:` a bucket from `stub_bucket/1` to put each page and screenshot in.
  """
  def put_design(%Task{} = task, options, opts \\ []) do
    for {option, position} <- Enum.with_index(options, 1) do
      option = Map.new(option, fn {field, value} -> {to_string(field), value} end)
      key = option["key"]
      html = option["html"] || "<h1>#{key}</h1>"
      png = option["png"] || "png #{key}"
      picked_at = if opts[:picked] == key, do: opts[:picked_at] || DateTime.utc_now()

      if opts[:bucket] do
        put_bucket_object(opts[:bucket], DesignOption.object_key(task.id, key, :page), "text/html", html)
        put_bucket_object(opts[:bucket], DesignOption.object_key(task.id, key, :screenshot), "image/png", png)
      end

      %DesignOption{project_id: task.project_id, task_id: task.id, position: position, picked_at: picked_at}
      |> DesignOption.changeset(Map.put_new(option, "summary", "#{option["title"]}."))
      |> DesignOption.built_changeset(html, png)
      |> Repo.insert!()
    end
  end
end
