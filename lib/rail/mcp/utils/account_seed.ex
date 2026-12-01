defmodule Rail.Mcp.Utils.AccountSeed do
  @moduledoc false

  alias Rail.Tools

  @doc """
  Runs the project's account seed `seed` in the sandbox `os_process` runs in, and returns the sign-in link it printed
  last and the email it named, as `{:ok, %{link:, email:}}`, `{:refused, text}` saying why nobody is signed in, or
  `{:error, reason}`.
  """
  def account_seed(seed, os_process) when is_binary(seed) do
    with {:ok, %{exit_code: 0, output: output}} <- Tools.run_in_sandbox(os_process, seed),
         "" <> link <- link(output) || {:no_link, output} do
      {:ok, %{link: link, email: email(output)}}
    else
      {:no_link, output} ->
        {:refused, "The account seed `#{seed}` printed no link to sign in with. It printed:\n#{tail(output)}"}

      {:ok, %{exit_code: code, output: output}} ->
        {:refused, "The account seed `#{seed}` exited with #{code}, so nobody is signed in. It printed:\n#{tail(output)}"}

      {:error, :timeout} ->
        {:refused, "The account seed `#{seed}` did not finish within two minutes, so nobody is signed in."}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The link is the last one printed, since a seed that logs what it is doing
  # prints its own paths on the way, and a sentence's full stop is not part of it.
  defp link(output) do
    case Regex.scan(~r{https?://[^\s"'<>]+}, output) do
      [] -> nil
      links -> links |> List.last() |> hd() |> String.trim_trailing(".") |> String.trim_trailing(",")
    end
  end

  defp email(output) do
    case Regex.run(~r/[\w.+-]+@[\w-]+(?:\.[\w-]+)+/u, output) do
      [email] -> email
      nil -> nil
    end
  end

  defp tail(output), do: output |> String.split("\n") |> Enum.take(-20) |> Enum.join("\n") |> String.slice(-2_000..-1//1)
end
