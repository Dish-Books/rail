defmodule Rail.Tools.Utils.RunnerArchive do
  @moduledoc false

  alias Rail.Tools.Clients.Docker

  @arches %{"x86_64" => "amd64", "amd64" => "amd64", "aarch64" => "arm64", "arm64" => "arm64"}

  @doc """
  The runner for the host's architecture, as a tar Docker unpacks at the root of a container before it starts:
  `{:ok, tar}`, or `{:error, "<path>: <reason>"}` when Rail has none for it.
  """
  def runner_archive do
    with {:ok, %{"Architecture" => machine}} <- Docker.info(),
         path = Path.join([Rail.runner_dir(), "linux-#{Map.get(@arches, machine, machine)}", "rail-runner"]),
         {:ok, binary} <- path |> File.read() |> said(path) do
      {:ok, tar([{"opt/", 0o755, nil}, {"opt/rail/", 0o755, nil}, {"opt/rail/rail-runner", 0o755, binary}])}
    end
  end

  # The few entries Docker needs, in the POSIX ustar format: a header block each, contents padded to 512, two empty
  # blocks to end.
  defp tar(entries) do
    blocks =
      Enum.map(entries, fn {name, mode, contents} ->
        size = if contents, do: byte_size(contents), else: 0
        header = header(name, mode, size, if(contents, do: "0", else: "5"))
        [header, contents || "", :binary.copy(<<0>>, rem(512 - rem(size, 512), 512))]
      end)

    IO.iodata_to_binary([blocks, :binary.copy(<<0>>, 1024)])
  end

  defp header(name, mode, size, type) do
    fields = fn checksum ->
      [
        pad(name, 100),
        octal(mode, 8),
        octal(0, 8),
        octal(0, 8),
        octal(size, 12),
        octal(0, 12),
        checksum,
        type,
        pad("", 100),
        "ustar\0",
        "00",
        pad("", 32),
        pad("", 32),
        octal(0, 8),
        octal(0, 8),
        pad("", 155),
        pad("", 12)
      ]
    end

    sum = "        " |> fields.() |> IO.iodata_to_binary() |> :binary.bin_to_list() |> Enum.sum()
    checksum = String.pad_leading(Integer.to_string(sum, 8), 6, "0") <> <<0, 32>>
    IO.iodata_to_binary(fields.(checksum))
  end

  defp octal(value, width), do: String.pad_leading(Integer.to_string(value, 8), width - 1, "0") <> <<0>>

  defp pad(text, width), do: text <> :binary.copy(<<0>>, width - byte_size(text))

  defp said({:ok, binary}, _path), do: {:ok, binary}
  defp said({:error, reason}, path), do: {:error, "#{path}: #{:file.format_error(reason)}"}
end
