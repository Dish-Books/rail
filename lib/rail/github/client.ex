defmodule Rail.GitHub.Client do
  @moduledoc """
  The one client for GitHub: the App's own credentials, and the keys a user signs
  commits with.

  There is no GitHub context around this. GitHub is not a thing Rail has business
  rules about — it is an API a few actions call — so they call this directly.

  It makes the call and hands back what GitHub said. The App authenticates as
  itself with a short-lived RS256 JWT and trades that for an installation token
  Rail can push with; a signing key belongs to a person and goes out with their
  own OAuth token.
  """

  use Nebulex.Caching, cache: Rail.Cache

  @api_url "https://api.github.com"
  @api_version "2022-11-28"
  @accept "application/vnd.github+json"
  @oauth_token_url "https://github.com/login/oauth/access_token"

  def config, do: Application.get_env(:rail, :github, [])

  @doc """
  Mints the App's JWT, good for ten minutes.

  Backdated a minute because GitHub rejects a token issued in its own future,
  and clocks drift.
  """
  def generate_jwt(opts \\ []) do
    with {:ok, app_id} <- app_id(),
         {:ok, pem} <- private_key() do
      now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)
      claims = %{"iat" => now - 60, "exp" => now + 600, "iss" => to_string(app_id)}

      {_jws, token} =
        pem
        |> JOSE.JWK.from_pem()
        |> JOSE.JWT.sign(%{"alg" => "RS256", "typ" => "JWT"}, claims)
        |> JOSE.JWS.compact()

      {:ok, token}
    end
  end

  @doc """
  Calls `fun` with a token for `installation_id` and returns what it returns. When GitHub refuses that token with a
  401 or a 403, as it does once the token is revoked or the installation's access has changed since it was minted,
  the kept token is forgotten and `fun` is called once more with a new one.
  """
  def with_installation_token(installation_id, fun, opts \\ []) do
    with {:ok, token} <- installation_token(installation_id, opts) do
      case fun.(token) do
        {:error, {:github_api_error, status, _body}} when status in [401, 403] ->
          forget_installation_token(installation_id)
          with {:ok, token} <- installation_token(installation_id, opts), do: fun.(token)

        result ->
          result
      end
    end
  end

  @doc "Forgets the token kept for `installation_id`, so the next caller gets a new one."
  @decorate cache_evict(key: {:installation_token, installation_id})
  def forget_installation_token(installation_id) when is_integer(installation_id), do: :ok

  @doc """
  Trades the App's JWT for a token scoped to one installation.

  The token lasts an hour, so each one is kept for 50 minutes and handed to every caller in that time, leaving
  the last of its hour for whatever is still using it. A refusal is never kept.
  """
  @decorate cacheable(
              key: {:installation_token, installation_id},
              match: &minted?/1,
              opts: [ttl: to_timeout(minute: 50)]
            )
  def installation_token(installation_id, opts \\ []) do
    with {:ok, jwt} <- generate_jwt(opts) do
      opts
      |> build_req()
      |> Req.post(
        url: "/app/installations/#{installation_id}/access_tokens",
        auth: {:bearer, jwt},
        headers: headers()
      )
      |> case do
        {:ok, %{status: status, body: %{"token" => token}}} when status in [200, 201] -> {:ok, token}
        {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Trades a person's refresh token for a new access token, and the refresh token that replaces the one spent.

  GitHub answers a refresh token it refuses with a 200 carrying an `error`, so only a body with an access
  token is a renewal.
  """
  def refresh_user_token(refresh_token, opts \\ []) do
    oauth = Application.get_env(:ueberauth, Ueberauth.Strategy.Github.OAuth, [])

    form = [
      grant_type: "refresh_token",
      refresh_token: refresh_token,
      client_id: oauth[:client_id],
      client_secret: oauth[:client_secret]
    ]

    opts
    |> build_req()
    |> Req.post(url: @oauth_token_url, form: form, headers: [{"accept", "application/json"}])
    |> case do
      {:ok, %{status: 200, body: %{"access_token" => _token} = body}} -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:github_token_refresh_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Registers `public_key` as a signing key on the token holder's account.

  A 403 is the token missing the `write:ssh_signing_key` scope, which is what a
  user who has not signed in since the scope was added will hit.
  """
  def create_signing_key(user_token, title, public_key, opts \\ []) do
    opts
    |> build_req()
    |> Req.post(
      url: "/user/ssh_signing_keys",
      auth: {:bearer, user_token},
      headers: headers(),
      json: %{title: title, key: public_key}
    )
    |> case do
      {:ok, %{status: status, body: %{"id" => id}}} when status in [200, 201] -> {:ok, id}
      {:ok, %{status: 403, body: _body}} -> {:error, :missing_scope}
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Removes a signing key. A key GitHub no longer has is already what was wanted.
  """
  def delete_signing_key(user_token, key_id, opts \\ []) do
    opts
    |> build_req()
    |> Req.delete(url: "/user/ssh_signing_keys/#{key_id}", auth: {:bearer, user_token}, headers: headers())
    |> case do
      {:ok, %{status: status}} when status in [204, 404] -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Finds the open pull request from `branch` in `repo` (`owner/name`), or nil.
  """
  def find_pull_request(token, repo, branch, opts \\ []) do
    [owner, _name] = String.split(repo, "/", parts: 2)

    opts
    |> build_req()
    |> Req.get(
      url: "/repos/#{repo}/pulls",
      params: [head: "#{owner}:#{branch}", state: "open"],
      auth: {:bearer, token},
      headers: headers()
    )
    |> case do
      {:ok, %{status: 200, body: [pull_request | _rest]}} -> {:ok, pull_request}
      {:ok, %{status: 200, body: []}} -> {:ok, nil}
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Opens a pull request in `repo` from the attrs GitHub takes: `title`, `head`,
  `base`, `body` and `draft`.
  """
  def create_pull_request(token, repo, attrs, opts \\ []) do
    opts
    |> build_req()
    |> Req.post(url: "/repos/#{repo}/pulls", auth: {:bearer, token}, headers: headers(), json: attrs)
    |> case do
      {:ok, %{status: 201, body: %{"number" => _number} = pull_request}} -> {:ok, pull_request}
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Takes a draft pull request out of draft. REST cannot, so this is GraphQL, by
  the pull request's node id.
  """
  def mark_pull_request_ready(token, node_id, opts \\ []) do
    query = """
    mutation($id: ID!) { markPullRequestReadyForReview(input: {pullRequestId: $id}) { pullRequest { isDraft } } }
    """

    opts
    |> build_req()
    |> Req.post(url: "/graphql", auth: {:bearer, token}, json: %{query: query, variables: %{id: node_id}})
    |> case do
      {:ok, %{status: 200, body: %{"data" => %{"markPullRequestReadyForReview" => %{}}}}} -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Changes a pull request in `repo`, from the attrs GitHub takes, such as `body`."
  def update_pull_request(token, repo, number, attrs, opts \\ []) do
    opts
    |> build_req()
    |> Req.patch(url: "/repos/#{repo}/pulls/#{number}", auth: {:bearer, token}, headers: headers(), json: attrs)
    |> case do
      {:ok, %{status: 200, body: %{"number" => _number} = pull_request}} -> {:ok, pull_request}
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Squash-merges a pull request in `repo` with GitHub's default title, leaving its branch in place, and
  returns the merge commit's sha. A refusal carries GitHub's status and body.
  """
  def merge_pull_request(token, repo, number, opts \\ []) do
    opts
    |> build_req()
    |> Req.put(
      url: "/repos/#{repo}/pulls/#{number}/merge",
      auth: {:bearer, token},
      headers: headers(),
      json: %{merge_method: "squash"}
    )
    |> case do
      {:ok, %{status: 200, body: %{"merged" => true, "sha" => sha}}} -> {:ok, sha}
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Submits an approving review on a pull request in `repo` as the token's holder, and returns the review. With no
  commit id, GitHub approves the current head. A refusal carries GitHub's status and body.
  """
  def approve_pull_request(token, repo, number, opts \\ []) do
    opts
    |> build_req()
    |> Req.post(
      url: "/repos/#{repo}/pulls/#{number}/reviews",
      auth: {:bearer, token},
      headers: headers(),
      json: %{event: "APPROVE"}
    )
    |> case do
      {:ok, %{status: 200, body: %{"id" => _id} = review}} -> {:ok, review}
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Posts `body` as a top-level comment on issue or pull request `number` in `repo`, as the token's holder, and returns
  the comment. A refusal carries GitHub's status and body.
  """
  def create_issue_comment(token, repo, number, body, opts \\ []) do
    opts
    |> build_req()
    |> Req.post(
      url: "/repos/#{repo}/issues/#{number}/comments",
      auth: {:bearer, token},
      headers: headers(),
      json: %{body: body}
    )
    |> case do
      {:ok, %{status: 201, body: %{"id" => _id} = comment}} -> {:ok, comment}
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Reads one pull request in `repo` by its number."
  def get_pull_request(token, repo, number, opts \\ []) do
    opts
    |> build_req()
    |> Req.get(url: "/repos/#{repo}/pulls/#{number}", auth: {:bearer, token}, headers: headers())
    |> case do
      {:ok, %{status: 200, body: %{"number" => _number} = pull_request}} -> {:ok, pull_request}
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  One page of pull requests in `repo`, filtered by GitHub's own params, such as
  `state`, `sort`, `direction`, `per_page` and `page`.
  """
  def list_pull_requests(token, repo, params, opts \\ []) do
    opts
    |> build_req()
    |> Req.get(url: "/repos/#{repo}/pulls", params: params, auth: {:bearer, token}, headers: headers())
    |> case do
      {:ok, %{status: 200, body: pull_requests}} when is_list(pull_requests) -> {:ok, pull_requests}
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Every inline review comment on a pull request, across all pages."
  def list_review_comments(token, repo, number, opts \\ []) do
    paginate(token, "/repos/#{repo}/pulls/#{number}/comments", opts)
  end

  @doc "Every review submitted on a pull request, with its body, across all pages."
  def list_reviews(token, repo, number, opts \\ []) do
    paginate(token, "/repos/#{repo}/pulls/#{number}/reviews", opts)
  end

  @doc "Compares `base` with `head` in `repo`: the commits between them and each file's patch."
  def compare_commits(token, repo, base, head, opts \\ []) do
    opts
    |> build_req()
    |> Req.get(url: "/repos/#{repo}/compare/#{base}...#{head}", auth: {:bearer, token}, headers: headers())
    |> case do
      {:ok, %{status: 200, body: %{"files" => _files} = comparison}} -> {:ok, comparison}
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp paginate(token, url, opts, page \\ 1, acc \\ []) do
    opts
    |> build_req()
    |> Req.get(url: url, params: [per_page: 100, page: page], auth: {:bearer, token}, headers: headers())
    |> case do
      {:ok, %{status: 200, body: items}} when length(items) == 100 -> paginate(token, url, opts, page + 1, acc ++ items)
      {:ok, %{status: 200, body: items}} when is_list(items) -> {:ok, acc ++ items}
      {:ok, %{status: status, body: body}} -> {:error, {:github_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp app_id do
    case config()[:app_id] do
      id when is_binary(id) and id != "" -> {:ok, id}
      id when is_integer(id) -> {:ok, id}
      _unset -> {:error, :missing_github_app_id}
    end
  end

  defp private_key do
    case config()[:private_key] do
      key when is_binary(key) and key != "" ->
        cond do
          String.contains?(key, "-----BEGIN") -> {:ok, key}
          File.exists?(key) -> {:ok, File.read!(key)}
          true -> {:error, :invalid_github_app_private_key}
        end

      _unset ->
        {:error, :missing_github_app_private_key}
    end
  end

  defp headers do
    [{"accept", @accept}, {"x-github-api-version", @api_version}]
  end

  defp build_req(opts) do
    [base_url: @api_url, retry: false]
    |> Req.new()
    |> Req.merge(Keyword.get(config(), :req_options, []))
    |> Req.merge(Keyword.get(opts, :req_options, []))
  end

  defp minted?({:ok, _token}), do: true
  defp minted?(_refused), do: false
end
