defmodule Rail.Tools.Utils.SandboxImage do
  @moduledoc false

  alias Rail.Tools.Clients.Docker

  @google_registry ~r/(^|[.-])(pkg\.dev|gcr\.io)$/

  @doc """
  Pulls `ref`, a project's sandbox image such as `<registry>/<image>:main`, and returns it pinned by the digest it
  pulled, `{:ok, "<registry>/<image>@sha256:..."}`: a sandbox keeps that for life, so one task keeps one toolchain
  however often `main` moves. A name with no registry in it may be an image this host built itself, which no registry
  gives, and is pinned by its id. `{:error, reason}` when it can't be pulled, or found when it names no registry.
  """
  def pin_image(ref) do
    pulled = pull(ref)

    if pulled == :ok or not registry?(ref) do
      with {:ok, image} <- Docker.inspect_image(ref), do: {:ok, pinned(ref, image)}
    else
      pulled
    end
  end

  @doc """
  Makes sure this host has `ref`, an image a sandbox was pinned to, pulling it by its digest when it has gone, as an
  image no container uses does when Docker prunes it. `:ok`, or `{:error, reason}`.
  """
  def ensure_image(ref) do
    case Docker.inspect_image(ref) do
      {:ok, _image} -> :ok
      {:error, {:docker_api_error, 404, _body}} -> pull(ref)
      {:error, reason} -> {:error, reason}
    end
  end

  defp pull(ref) do
    with {:ok, auth} <- registry_auth(ref), do: Docker.pull_image(ref, auth)
  end

  # Among the digests the registries gave this image, the one from the repository `ref` names.
  defp pinned(ref, %{"Id" => id} = image) do
    repository = repository(ref)

    image
    |> Map.get("RepoDigests", [])
    |> Enum.find(id, &(repository(&1) == repository))
  end

  # As Docker reads a name: its first part is a registry when it has a dot or a port, or is localhost.
  defp registry?(ref) do
    case String.split(ref, "/", parts: 2) do
      [host, _path] -> String.contains?(host, [".", ":"]) or host == "localhost"
      [_name] -> false
    end
  end

  defp repository(ref) do
    case String.split(ref, "@", parts: 2) do
      [name, _digest] -> name
      [name] -> String.replace(name, ~r/:[^:\/]+$/, "")
    end
  end

  # Artifact Registry takes Rail's own Google identity, which Docker needs handed to it: it reads no credential helper
  # for a pull asked through its API. Any other registry is pulled from as anyone.
  defp registry_auth(ref) do
    host = ref |> String.split("/", parts: 2) |> hd()

    if Rail.goth_enabled?() and registry?(ref) and Regex.match?(@google_registry, host) do
      with {:ok, token} <- token() do
        auth = Jason.encode!(%{username: "oauth2accesstoken", password: token, serveraddress: host})
        {:ok, Base.url_encode64(auth)}
      end
    else
      {:ok, nil}
    end
  end

  # Goth exits when its server is slow or gone and raises when no credentials resolve; either fails the one pull.
  defp token do
    case Goth.fetch(Rail.Goth) do
      {:ok, %{token: token}} -> {:ok, token}
      {:error, reason} -> {:error, {:goth_unavailable, reason}}
    end
  catch
    :exit, reason -> {:error, {:goth_unavailable, reason}}
  end
end
