defmodule MobDev.GooglePlay.CloudSetup do
  @moduledoc """
  Google Cloud REST API operations for the Play Store setup wizard.

  Covers the three Google Cloud steps that `mix mob.setup.google_play` automates:
  - Enabling the Android Publisher API in a Cloud project
  - Creating a `play-publisher` service account
  - Generating and saving a JSON key for that service account

  All functions take an OAuth2 `access_token` obtained from `MobDev.GooglePlay.OAuth`.

  The functions that call Google take an optional last `io` argument, a map
  that overrides the I/O they do (see `default_io/0`): `:get` and `:post`
  (`MobDev.GooglePlay.HTTP`), `:sleep`, `:info` (progress lines) and
  `:save_key`. Tests pass fakes for them to pin the requests made and their
  order.

  ## API surface used

  | Step | API |
  |------|-----|
  | List projects | Cloud Resource Manager v3 |
  | Enable Android Publisher API | Service Usage v1 |
  | Create service account | IAM v1 |
  | Create JSON key | IAM v1 |
  """

  alias MobDev.GooglePlay.HTTP

  @crm "https://cloudresourcemanager.googleapis.com/v3"
  @iam "https://iam.googleapis.com/v1"
  @service_usage "https://serviceusage.googleapis.com/v1"
  @publisher_api "androidpublisher.googleapis.com"
  @service_account_id "play-publisher"
  # Waits between key creation attempts while a new service account
  # propagates (~90 s in total).
  @key_retry_delays_ms [2_000, 4_000, 8_000, 15_000, 30_000, 30_000]

  @doc """
  The real I/O: `MobDev.GooglePlay.HTTP`, `Process.sleep/1`, the Mix shell and
  `save_key_file/2`. A map passed as `io` is merged over it.
  """
  @spec default_io() :: map()
  def default_io do
    %{
      get: &HTTP.get/2,
      post: &HTTP.post/3,
      sleep: &Process.sleep/1,
      info: fn message -> Mix.shell().info(message) end,
      save_key: &save_key_file/2
    }
  end

  defp io(overrides), do: Map.merge(default_io(), overrides)

  # ── Projects ─────────────────────────────────────────────────────────────────

  @doc """
  Lists Google Cloud projects accessible to the authenticated user.

  Returns `{:ok, [%{"projectId" => id, "displayName" => name, ...}]}` or
  `{:error, reason}`.
  """
  @spec list_projects(String.t(), map()) :: {:ok, [map()]} | {:error, String.t()}
  def list_projects(token, io \\ %{}) do
    HTTP.ensure_started!()
    list_project_pages(token, io(io), nil, [])
  end

  # `projects:search` may return fewer projects than `pageSize` and a
  # `nextPageToken`: follow it until there is none.
  defp list_project_pages(token, io, page_token, acc) do
    case io.get.(build_list_projects_url(page_token), HTTP.json_headers(token)) do
      {:ok, resp} ->
        acc = acc ++ parse_projects_response(resp)

        case resp do
          %{"nextPageToken" => next} when is_binary(next) and next != "" ->
            list_project_pages(token, io, next, acc)

          _ ->
            {:ok, acc}
        end

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Builds the Cloud Resource Manager URL that lists the user's projects.

  Uses v3 `projects:search`, which returns every project the caller can
  access. v3 `projects.list` (`GET /v3/projects`) requires a `parent`
  (an organization or folder) and fails with "invalid parent name"
  without one. `state:ACTIVE` leaves out projects pending deletion, which
  `projects:search` returns too. `page_token` is the previous response's
  `nextPageToken`.

  Pure function — useful for testing and debugging.
  """
  @spec build_list_projects_url(String.t() | nil) :: String.t()
  def build_list_projects_url(page_token \\ nil) do
    params = [query: "state:ACTIVE", pageSize: 100]
    params = if page_token, do: params ++ [pageToken: page_token], else: params
    "#{@crm}/projects:search?" <> URI.encode_query(params)
  end

  @doc """
  Parses the `projects` list from a Cloud Resource Manager response body.

  Pure function — used for testing without HTTP calls.
  """
  @spec parse_projects_response(map()) :: [map()]
  def parse_projects_response(%{"projects" => projects}), do: projects
  def parse_projects_response(_), do: []

  # ── Enable API ───────────────────────────────────────────────────────────────

  @doc """
  Enables the Android Publisher API in the given Cloud project.

  The operation may take up to 60 seconds; this function polls until complete.
  Returns `:ok` or `{:error, reason}`.
  """
  @spec enable_publisher_api(String.t(), String.t(), map()) :: :ok | {:error, String.t()}
  def enable_publisher_api(token, project_id, io \\ %{}) do
    HTTP.ensure_started!()
    io = io(io)
    url = build_enable_api_url(project_id, @publisher_api)

    with {:ok, resp} <- io.post.(url, HTTP.json_headers(token), "{}") do
      case classify_enable_response(resp) do
        {:poll, op_name} -> poll_operation(token, op_name, io)
        result -> result
      end
    end
  end

  @doc """
  Decides what to do with the long-running operation returned by a Service
  Usage `:enable` call.

  Returns `:ok` when the operation is already done, `{:poll, op_name}` when it
  is still running, or `{:error, reason}`.

  `done` is checked before `name`: an operation that completes immediately
  (e.g. the API is already enabled) comes back with `done: true` and a
  placeholder name such as `"operations/noop.DONE_OPERATION"`, which the
  operations endpoint rejects with HTTP 400 "Invalid operation id".

  Pure function — useful for testing and debugging.
  """
  @spec classify_enable_response(map()) :: :ok | {:poll, String.t()} | {:error, String.t()}
  def classify_enable_response(%{"done" => true, "error" => err}),
    do: {:error, "Operation failed: #{inspect(err)}"}

  def classify_enable_response(%{"done" => true}), do: :ok
  def classify_enable_response(%{"name" => op_name}), do: {:poll, op_name}

  def classify_enable_response(resp),
    do: {:error, "Unexpected enable API response: #{inspect(resp)}"}

  @doc """
  Builds the Service Usage API URL for enabling a specific service.

  Pure function — useful for testing and debugging.
  """
  @spec build_enable_api_url(String.t(), String.t()) :: String.t()
  def build_enable_api_url(project_id, service_name) do
    "#{@service_usage}/projects/#{project_id}/services/#{service_name}:enable"
  end

  # ── Service account ──────────────────────────────────────────────────────────

  @doc """
  Creates the `play-publisher` service account in the given Cloud project.

  Returns `{:ok, email}` where `email` is the service account email, or
  `{:error, reason}`.

  If the service account already exists (HTTP 409), returns its email
  without error.
  """
  @spec create_service_account(String.t(), String.t(), String.t(), map()) ::
          {:ok, String.t()} | {:error, String.t()}
  def create_service_account(
        token,
        project_id,
        display_name \\ "Mob Play Publisher",
        io \\ %{}
      ) do
    HTTP.ensure_started!()
    url = "#{@iam}/projects/#{project_id}/serviceAccounts"

    body =
      Jason.encode!(%{
        "accountId" => @service_account_id,
        "serviceAccount" => %{"displayName" => display_name}
      })

    case io(io).post.(url, HTTP.json_headers(token), body) do
      {:ok, %{"email" => email}} ->
        {:ok, email}

      {:error, "HTTP 409: " <> _} ->
        # Already exists — derive the email from the project ID.
        {:ok, "#{@service_account_id}@#{project_id}.iam.gserviceaccount.com"}

      {:error, _} = err ->
        err
    end
  end

  # ── JSON key ─────────────────────────────────────────────────────────────────

  @doc """
  Creates a JSON key for the given service account and saves it to disk.

  The key is written to `~/.google_play/{filename}.json` (mode 600).
  Returns `{:ok, path}` where `path` is the absolute path to the saved file,
  or `{:error, reason}`.
  """
  @spec create_and_save_key(String.t(), String.t(), String.t(), String.t(), map()) ::
          {:ok, Path.t()} | {:error, String.t()}
  def create_and_save_key(token, project_id, service_account_email, filename, io \\ %{}) do
    HTTP.ensure_started!()
    io = io(io)
    url = "#{@iam}/projects/#{project_id}/serviceAccounts/#{service_account_email}/keys"

    case post_key(url, token, @key_retry_delays_ms, io) do
      {:ok, %{"privateKeyData" => b64_json}} ->
        io.save_key.(b64_json, filename)

      {:ok, resp} ->
        {:error, "Unexpected key creation response: #{inspect(resp)}"}

      {:error, _} = err ->
        err
    end
  end

  # A service account can take 60 seconds or more to become usable after it
  # is created; until then IAM answers 404 "does not exist" for it.
  defp post_key(url, token, delays, io) do
    result = io.post.(url, HTTP.json_headers(token), "{}")

    case delays do
      [delay | rest] ->
        if retry_key_creation?(result) do
          io.info.(
            "  Service account not visible to IAM yet, retrying in #{div(delay, 1000)} s..."
          )

          io.sleep.(delay)
          post_key(url, token, rest, io)
        else
          result
        end

      [] ->
        result
    end
  end

  @doc """
  Whether a key creation result means the service account is not visible yet.

  IAM is eventually consistent: right after `create_service_account/3`, the
  keys endpoint answers HTTP 404 for the new account.

  Pure function — useful for testing and debugging.
  """
  @spec retry_key_creation?({:ok, map()} | {:error, String.t()}) :: boolean()
  def retry_key_creation?({:error, "HTTP 404: " <> _}), do: true
  def retry_key_creation?(_), do: false

  @doc """
  Decodes a base64url-encoded service account JSON key and saves it to disk.

  The `b64_json` parameter is the `privateKeyData` field from the IAM keys API
  response (standard base64, not URL-safe). Saved to `~/.google_play/{filename}.json`
  with mode 600.

  Pure IO side-effect (no HTTP) — useful for testing.
  """
  @spec save_key_file(String.t(), String.t()) :: {:ok, Path.t()} | {:error, String.t()}
  def save_key_file(b64_json, filename) do
    dir = Path.expand("~/.google_play")
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{filename}.json")

    with {:ok, json_bytes} <- Base.decode64(b64_json, padding: true),
         :ok <- File.write(path, json_bytes),
         :ok <- File.chmod(path, 0o600) do
      {:ok, path}
    else
      :error -> {:error, "Could not base64-decode the key data returned by Google"}
      {:error, reason} -> {:error, "Could not write key file: #{inspect(reason)}"}
    end
  end

  # ── Long-running operation polling ──────────────────────────────────────────

  defp poll_operation(token, op_name, io, attempts \\ 0)

  defp poll_operation(_token, op_name, _io, 20) do
    {:error, "Timed out waiting for operation #{op_name} to complete"}
  end

  defp poll_operation(token, op_name, io, attempts) do
    url = "#{@service_usage}/#{op_name}"

    case io.get.(url, HTTP.json_headers(token)) do
      {:ok, %{"done" => true, "error" => err}} ->
        {:error, "Operation failed: #{inspect(err)}"}

      {:ok, %{"done" => true}} ->
        :ok

      {:ok, _} ->
        io.sleep.(3_000 + attempts * 1_000)
        poll_operation(token, op_name, io, attempts + 1)

      {:error, _} = err ->
        err
    end
  end
end
