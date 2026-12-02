defmodule MobDev.GooglePlay.SetupWizardTest do
  use ExUnit.Case, async: true

  # SetupWizard is interactive (Mix.shell prompts) and makes network calls,
  # so we test the pure helper logic extracted from it rather than the wizard flow.
  #
  # Integration testing of the full wizard is done manually on a real developer
  # account — see guides/publishing_to_google_play.md for the expected flow.

  alias MobDev.GooglePlay.CloudSetup
  alias MobDev.GooglePlay.PlaySetup
  alias MobDev.GooglePlay.SetupWizard

  defmodule Shell do
    def info(message) do
      Process.put(:wizard_messages, [message | Process.get(:wizard_messages, [])])
      :ok
    end

    def prompt(_message), do: "123"
  end

  # ── Key filename derivation ──────────────────────────────────────────────────
  # Mirrors the logic in SetupWizard.default_key_filename/1.

  describe "key filename from package name" do
    test "uses the last segment of the package name" do
      assert key_filename_for("com.example.myapp") == "myapp-service-account"
    end

    test "works for two-segment package names" do
      assert key_filename_for("example.myapp") == "myapp-service-account"
    end

    test "works for single-segment package name" do
      assert key_filename_for("myapp") == "myapp-service-account"
    end
  end

  # ── Project selection logic ──────────────────────────────────────────────────
  # Mirrors SetupWizard.pick_project/2 logic for unit testing.

  describe "project selection by number" do
    test "selects first project when user enters 1" do
      projects = [
        %{"projectId" => "proj-a", "displayName" => "A"},
        %{"projectId" => "proj-b", "displayName" => "B"}
      ]

      assert pick_project(projects, "1") == {:ok, "proj-a"}
    end

    test "selects last project when user enters the last number" do
      projects = [
        %{"projectId" => "proj-a", "displayName" => "A"},
        %{"projectId" => "proj-b", "displayName" => "B"},
        %{"projectId" => "proj-c", "displayName" => "C"}
      ]

      assert pick_project(projects, "3") == {:ok, "proj-c"}
    end

    test "selects by project ID string" do
      projects = [%{"projectId" => "my-project-123", "displayName" => "My Project"}]
      assert pick_project(projects, "my-project-123") == {:ok, "my-project-123"}
    end

    test "returns error for out-of-range number" do
      projects = [%{"projectId" => "proj-a", "displayName" => "A"}]
      assert {:error, _} = pick_project(projects, "5")
    end

    test "returns error for unknown project ID" do
      projects = [%{"projectId" => "proj-a", "displayName" => "A"}]
      assert {:error, _} = pick_project(projects, "proj-unknown")
    end

    test "returns error for 0" do
      projects = [%{"projectId" => "proj-a", "displayName" => "A"}]
      assert {:error, _} = pick_project(projects, "0")
    end
  end

  # ── grant_request shape integration ─────────────────────────────────────────
  # Verify the JSON bodies we'd POST to the users and grants APIs are well-formed.

  describe "grant request body" do
    test "account-level user request is valid JSON with required fields" do
      req = PlaySetup.build_user_request("123", "sa@proj.iam.gserviceaccount.com", nil)
      decoded = req |> Jason.encode!() |> Jason.decode!()

      assert decoded["email"] == "sa@proj.iam.gserviceaccount.com"
      assert [_ | _] = decoded["developerAccountPermissions"]
    end

    test "app-level grant request is valid JSON with required fields" do
      req =
        PlaySetup.build_grant_request("123", "sa@proj.iam.gserviceaccount.com", "com.example.app")

      decoded = req |> Jason.encode!() |> Jason.decode!()

      assert decoded["packageName"] == "com.example.app"
      assert [_ | _] = decoded["appLevelPermissions"]
    end
  end

  describe "attempt_grant_via_api/5" do
    setup do
      Process.delete(:wizard_messages)
      :ok
    end

    test "reports success when release access is granted for a new or existing user" do
      for post_replies <- [
            [{:ok, %{}}, {:ok, %{}}],
            [{:error, "HTTP 409: already exists"}, {:error, "HTTP 409: already exists"}]
          ] do
        Process.delete(:wizard_messages)
        io = replies(post_replies)

        assert :ok =
                 SetupWizard.attempt_grant_via_api(
                   Shell,
                   "token",
                   "sa@example.com",
                   "com.example.app",
                   io
                 )

        assert wizard_output() =~ "Release access granted"
      end
    end

    test "says a newly created user was added when the app grant fails" do
      io = replies([{:ok, %{}}, {:error, "HTTP 404: Package not found"}])

      assert :ok =
               SetupWizard.attempt_grant_via_api(
                 Shell,
                 "token",
                 "sa@example.com",
                 "com.example.app",
                 io
               )

      output = wizard_output()
      assert output =~ "sa@example.com was added to your developer account"
      assert output =~ "permission yet"
    end

    test "says a 409 user already existed when the app grant fails" do
      io =
        replies([{:error, "HTTP 409: already exists"}, {:error, "HTTP 404: Package not found"}])

      assert :ok =
               SetupWizard.attempt_grant_via_api(
                 Shell,
                 "token",
                 "sa@example.com",
                 "com.example.app",
                 io
               )

      output = wizard_output()
      assert output =~ "sa@example.com was already in your developer account"
      assert output =~ "app permission was not added"
      refute output =~ "was added to your developer account"
    end

    test "prints an unexpected tuple reason instead of raising" do
      io = replies([{:error, {:quota, :exceeded}}])

      assert :ok =
               SetupWizard.attempt_grant_via_api(
                 Shell,
                 "token",
                 "sa@example.com",
                 "com.example.app",
                 io
               )

      output = wizard_output()
      assert output =~ "{:quota, :exceeded}"
      assert output =~ "Complete either part in Play Console"
      assert output =~ "Either part sends the same invitation"
      refute output =~ "two steps"
    end
  end

  # ── Cloud setup URL construction ─────────────────────────────────────────────

  describe "enable API URL for well-known projects" do
    test "project IDs with dashes are handled correctly" do
      url =
        CloudSetup.build_enable_api_url("my-cool-project-123", "androidpublisher.googleapis.com")

      assert url =~ "my-cool-project-123"
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────────────

  # Mirrors SetupWizard.default_key_filename/1
  defp key_filename_for(package_name) do
    package_name
    |> String.split(".")
    |> List.last()
    |> Kernel.<>("-service-account")
  end

  # Mirrors SetupWizard.pick_project/2
  defp pick_project(projects, input) do
    case Integer.parse(input) do
      {n, ""} when n >= 1 and n <= length(projects) ->
        {:ok, Enum.at(projects, n - 1)["projectId"]}

      _ ->
        if Enum.any?(projects, &(&1["projectId"] == input)) do
          {:ok, input}
        else
          {:error, "Unknown project: #{input}"}
        end
    end
  end

  defp replies(replies) do
    {:ok, agent} = Agent.start_link(fn -> replies end)

    %{
      post: fn _url, _headers, _body ->
        Agent.get_and_update(agent, fn [reply | rest] -> {reply, rest} end)
      end
    }
  end

  defp wizard_output do
    :wizard_messages
    |> Process.get([])
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  # ── keystore.properties passphrase handling (MOB-71) ─────────────────────────

  describe "keystore_properties_content/1" do
    test "does NOT bake a trailing newline from Mix.shell().prompt/1 into the stored password" do
      # `Mix.shell().prompt/1` returns the whole line including the trailing
      # \n. Before MOB-71 that newline flowed straight into `-storepass` at
      # keytool time AND into `keystore.properties`, so Gradle later signed
      # every release with `secret\n` — a password nobody can retype on the
      # next Play upload. Revert the `String.trim/1` in
      # `keystore_properties_content/1` and this assertion fails: the file
      # would contain `storePassword=secret\n\nkeyAlias=...`.
      content = SetupWizard.keystore_properties_content("secret\n")

      assert content =~ ~r/^storePassword=secret$/m
      assert content =~ ~r/^keyPassword=secret$/m
      refute content =~ "storePassword=secret\n\n"
    end

    test "strips leading/trailing whitespace so a pasted password does not carry surrounding blanks" do
      # Password managers often add a leading space when auto-typing into a
      # terminal prompt; users occasionally add a trailing space by habit.
      # Either would produce a keystore Gradle can never open again.
      content = SetupWizard.keystore_properties_content("  secret  ")

      assert content =~ ~r/^storePassword=secret$/m
      assert content =~ ~r/^keyPassword=secret$/m
    end

    test "leaves an already-clean passphrase alone" do
      content = SetupWizard.keystore_properties_content("secret")

      assert content =~ ~r/^storePassword=secret$/m
      assert content =~ ~r/^keyPassword=secret$/m
      assert content =~ ~r/^storeFile=upload_jks\.keystore$/m
      assert content =~ ~r/^keyAlias=upload$/m
    end
  end
end
