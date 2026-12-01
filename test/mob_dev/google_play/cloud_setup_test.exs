defmodule MobDev.GooglePlay.CloudSetupTest do
  use ExUnit.Case, async: true

  alias MobDev.GooglePlay.CloudSetup

  # ── retry_key_creation?/1 ────────────────────────────────────────────────────

  describe "retry_key_creation?/1" do
    # Regression: step 5 of `mix mob.setup.google_play` failed when it asked
    # for a key right after step 4 created the service account.
    test "retries while a new service account is not visible yet" do
      result =
        {:error,
         "HTTP 404: Service account projects/p/serviceAccounts/play-publisher@p.iam.gserviceaccount.com does not exist."}

      assert CloudSetup.retry_key_creation?(result)
    end

    test "does not retry other errors" do
      refute CloudSetup.retry_key_creation?({:error, "HTTP 403: Permission denied"})
      refute CloudSetup.retry_key_creation?({:error, "HTTP request failed: :timeout"})
    end

    test "does not retry a success" do
      refute CloudSetup.retry_key_creation?({:ok, %{"privateKeyData" => "e30="}})
    end
  end

  # ── build_enable_api_url/2 ───────────────────────────────────────────────────

  describe "build_enable_api_url/2" do
    test "builds correct Service Usage API URL" do
      url = CloudSetup.build_enable_api_url("my-project-123", "androidpublisher.googleapis.com")

      assert url ==
               "https://serviceusage.googleapis.com/v1/projects/my-project-123/services/androidpublisher.googleapis.com:enable"
    end

    test "encodes the project ID in the path" do
      url = CloudSetup.build_enable_api_url("some-project", "some.api.googleapis.com")
      assert url =~ "/projects/some-project/"
    end

    test "appends :enable action" do
      url = CloudSetup.build_enable_api_url("proj", "api.googleapis.com")
      assert String.ends_with?(url, ":enable")
    end
  end

  # ── classify_enable_response/1 ───────────────────────────────────────────────

  describe "classify_enable_response/1" do
    # Regression: polling this placeholder name failed step 3 of
    # `mix mob.setup.google_play` with HTTP 400 "Invalid operation id".
    test "treats an immediately done operation as success without polling" do
      resp = %{"name" => "operations/noop.DONE_OPERATION", "done" => true, "response" => %{}}
      assert CloudSetup.classify_enable_response(resp) == :ok
    end

    test "reports the error of an immediately failed operation" do
      resp = %{"name" => "operations/abc", "done" => true, "error" => %{"code" => 7}}
      assert {:error, "Operation failed: " <> _} = CloudSetup.classify_enable_response(resp)
    end

    test "polls a running operation by name" do
      assert CloudSetup.classify_enable_response(%{"name" => "operations/acf.p2-123"}) ==
               {:poll, "operations/acf.p2-123"}
    end

    test "rejects a response that is neither done nor named" do
      assert {:error, "Unexpected enable API response: " <> _} =
               CloudSetup.classify_enable_response(%{})
    end
  end

  # ── build_list_projects_url/0 ────────────────────────────────────────────────

  describe "build_list_projects_url/0" do
    # Regression: v3 `GET /projects` requires a `parent` and failed step 2 of
    # `mix mob.setup.google_play` with "invalid parent name".
    test "searches all accessible projects with Cloud Resource Manager v3" do
      assert CloudSetup.build_list_projects_url() ==
               "https://cloudresourcemanager.googleapis.com/v3/projects:search?query=state%3AACTIVE&pageSize=100"
    end
  end

  # ── parse_projects_response/1 ────────────────────────────────────────────────

  describe "parse_projects_response/1" do
    test "returns projects list from a valid response" do
      resp = %{
        "projects" => [
          %{"projectId" => "project-a", "displayName" => "Project A"},
          %{"projectId" => "project-b", "displayName" => "Project B"}
        ]
      }

      result = CloudSetup.parse_projects_response(resp)
      assert [_, _] = result
      assert Enum.any?(result, &(&1["projectId"] == "project-a"))
    end

    test "returns empty list when projects key is missing" do
      assert CloudSetup.parse_projects_response(%{}) == []
    end

    test "returns empty list when projects is empty" do
      assert CloudSetup.parse_projects_response(%{"projects" => []}) == []
    end

    test "passes through project map fields unchanged" do
      project = %{"projectId" => "my-proj", "displayName" => "My Project", "state" => "ACTIVE"}
      resp = %{"projects" => [project]}
      [result] = CloudSetup.parse_projects_response(resp)
      assert result == project
    end
  end

  # ── save_key_file/2 ─────────────────────────────────────────────────────────

  describe "save_key_file/2" do
    test "decodes base64 and writes JSON to ~/.google_play/{filename}.json" do
      json = Jason.encode!(%{"type" => "service_account", "project_id" => "test"})
      b64 = Base.encode64(json)
      filename = "test-key-#{:erlang.unique_integer([:positive])}"

      assert {:ok, path} = CloudSetup.save_key_file(b64, filename)

      on_exit(fn -> File.rm(path) end)

      assert String.ends_with?(path, "#{filename}.json")
      assert File.exists?(path)
      assert File.read!(path) == json
    end

    test "sets file permissions to 600" do
      json = "{}"
      b64 = Base.encode64(json)
      filename = "test-perms-#{:erlang.unique_integer([:positive])}"

      {:ok, path} = CloudSetup.save_key_file(b64, filename)
      on_exit(fn -> File.rm(path) end)

      {:ok, stat} = File.stat(path)
      assert Bitwise.band(stat.mode, 0o777) == 0o600
    end

    test "returns error for invalid base64" do
      assert {:error, _} = CloudSetup.save_key_file("not-valid-base64!!!", "test-key")
    end

    test "saves to ~/.google_play/ directory" do
      b64 = Base.encode64("{}")
      filename = "test-dir-#{:erlang.unique_integer([:positive])}"

      {:ok, path} = CloudSetup.save_key_file(b64, filename)
      on_exit(fn -> File.rm(path) end)

      expected_dir = Path.expand("~/.google_play")
      assert Path.dirname(path) == expected_dir
    end
  end

  # ── The requests each step makes, in order ───────────────────────────────────

  # An io map whose calls are sent to the test process; `get`/`post` answer
  # from the given replies, in order.
  defp recording_io(posts, gets \\ []) do
    test_pid = self()
    {:ok, agent} = Agent.start_link(fn -> %{post: posts, get: gets} end)

    reply = fn kind ->
      Agent.get_and_update(agent, fn state ->
        [r | rest] = Map.fetch!(state, kind)
        {r, Map.put(state, kind, rest)}
      end)
    end

    %{
      get: fn url, _headers ->
        send(test_pid, {:get, url})
        reply.(:get)
      end,
      post: fn url, _headers, _body ->
        send(test_pid, {:post, url})
        reply.(:post)
      end,
      sleep: fn ms -> send(test_pid, {:sleep, ms}) end,
      info: fn msg -> send(test_pid, {:info, msg}) end,
      save_key: fn b64, filename ->
        send(test_pid, {:save_key, b64, filename})
        {:ok, "/keys/#{filename}.json"}
      end
    }
  end

  defp drain_mailbox(acc \\ []) do
    receive do
      msg -> drain_mailbox([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "list_projects/2" do
    test "GETs the search URL" do
      io = recording_io([], [{:ok, %{"projects" => [%{"projectId" => "p"}]}}])

      assert {:ok, [%{"projectId" => "p"}]} = CloudSetup.list_projects("t", io)
      assert_received {:get, url}
      assert url == CloudSetup.build_list_projects_url()
    end

    test "follows nextPageToken until the last page" do
      io =
        recording_io([], [
          {:ok, %{"projects" => [%{"projectId" => "a"}], "nextPageToken" => "tok"}},
          {:ok, %{"projects" => [%{"projectId" => "b"}]}}
        ])

      assert {:ok, [%{"projectId" => "a"}, %{"projectId" => "b"}]} =
               CloudSetup.list_projects("t", io)

      assert [{:get, first}, {:get, second}] = drain_mailbox()
      assert first == CloudSetup.build_list_projects_url()
      assert second == CloudSetup.build_list_projects_url("tok")
      assert second =~ "pageToken=tok"
    end
  end

  describe "create_service_account/4" do
    test "an existing account (HTTP 409) gives its derived email" do
      io = recording_io([{:error, "HTTP 409: already exists"}])

      assert {:ok, "play-publisher@my-proj.iam.gserviceaccount.com"} =
               CloudSetup.create_service_account("t", "my-proj", "Mob Play Publisher", io)

      assert_received {:post, "https://iam.googleapis.com/v1/projects/my-proj/serviceAccounts"}
    end
  end

  describe "enable_publisher_api/3" do
    test "an already enabled API returns :ok without polling the placeholder operation" do
      # Regression (step 3): the placeholder name was polled and Google answered
      # HTTP 400 "Invalid operation id".
      io =
        recording_io([{:ok, %{"name" => "operations/noop.DONE_OPERATION", "done" => true}}])

      assert :ok = CloudSetup.enable_publisher_api("t", "my-proj", io)
      assert_received {:post, url}
      assert url == CloudSetup.build_enable_api_url("my-proj", "androidpublisher.googleapis.com")
      refute_received {:get, _}
    end

    test "polls a running operation until it is done" do
      io =
        recording_io(
          [{:ok, %{"name" => "operations/acf.123"}}],
          [{:ok, %{"done" => false}}, {:ok, %{"done" => true}}]
        )

      assert :ok = CloudSetup.enable_publisher_api("t", "my-proj", io)
      assert_received {:get, "https://serviceusage.googleapis.com/v1/operations/acf.123"}
      assert_received {:sleep, _}
      assert_received {:get, "https://serviceusage.googleapis.com/v1/operations/acf.123"}
    end
  end

  describe "create_and_save_key/5" do
    @sa "play-publisher@my-proj.iam.gserviceaccount.com"

    test "retries a 404 while the account propagates, saying so, then saves the key" do
      # Regression (step 5): a key requested right after the account was
      # created failed with "Service account ... does not exist".
      not_yet = {:error, "HTTP 404: Service account #{@sa} does not exist."}
      io = recording_io([not_yet, not_yet, {:ok, %{"privateKeyData" => "a2V5"}}])

      assert {:ok, "/keys/play.json"} =
               CloudSetup.create_and_save_key("t", "my-proj", @sa, "play", io)

      # The whole sequence, in order: the line comes before each wait.
      assert [
               {:post, url},
               {:info, info1},
               {:sleep, 2_000},
               {:post, url},
               {:info, info2},
               {:sleep, 4_000},
               {:post, url},
               {:save_key, "a2V5", "play"}
             ] = drain_mailbox()

      assert url =~ "/projects/my-proj/serviceAccounts/#{@sa}/keys"
      assert info1 =~ "retrying in 2 s"
      assert info2 =~ "retrying in 4 s"
    end

    test "does not retry another error" do
      io = recording_io([{:error, "HTTP 403: Permission denied"}])

      assert {:error, "HTTP 403: Permission denied"} =
               CloudSetup.create_and_save_key("t", "my-proj", @sa, "play", io)

      assert_received {:post, _}
      refute_received {:post, _}
      refute_received {:sleep, _}
    end

    test "gives up after the last delay" do
      not_yet = {:error, "HTTP 404: Service account #{@sa} does not exist."}
      io = recording_io(List.duplicate(not_yet, 7))

      assert {:error, "HTTP 404: " <> _} =
               CloudSetup.create_and_save_key("t", "my-proj", @sa, "play", io)

      for _ <- 1..7, do: assert_received({:post, _})
      refute_received {:post, _}
    end
  end
end
