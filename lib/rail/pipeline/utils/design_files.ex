defmodule Rail.Pipeline.Utils.DesignFiles do
  @moduledoc false

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task

  @doc """
  `task`'s `design/manifest.json` and, once the human picked, `design/picked`, as turn files written from its options.
  """
  def design_files(%Task{scratch_path: scratch_path} = task) do
    case Pipeline.read_design(task) do
      %{options: options, picked: picked} ->
        entries =
          for option <- options,
              do: Map.new([:key, :title, :summary, :good_at, :costs, :assumptions], &{to_string(&1), option[&1]})

        manifest = Jason.encode!(%{"options" => entries}, pretty: true)
        files = [{"manifest.json", manifest} | if(is_binary(picked), do: [{"picked", picked}], else: [])]
        for {name, data} <- files, do: %{path: Path.join([scratch_path, "design", name]), data: data, mode: 0o644}

      nil ->
        []
    end
  end
end
