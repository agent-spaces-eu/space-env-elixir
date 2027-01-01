defmodule SpaceEnv.MockTest do
  use ExUnit.Case, async: true

  import SpaceEnv.Conformance

  alias SpaceEnv.{
    Agents,
    Buckets,
    Credentials,
    Files,
    Identity,
    Machines,
    Messages,
    Meta,
    Mock,
    Services,
    Topics
  }

  setup do
    {:ok, mock} = Mock.start_link(vm: "issue-42", space: "web", secrets: %{"DB_PASSWORD" => "pw"})
    %{mock: mock, client: SpaceEnv.new(mock: mock)}
  end

  test "messages: delivered, received with a lease, acknowledged", %{mock: mock, client: c} do
    Mock.deliver(mock, %{
      type: "agent",
      from: "planner",
      payload: %{role: "ROLE_USER", contextId: "issue-42", parts: [%{text: "Build it"}]}
    })

    message =
      assert_conforms(
        "receiveMessage",
        Messages.receive_message(c, %{context: "issue-42", lease_s: 60})
      )

    assert %{"message" => %{"id" => id, "from" => "planner", "to" => "issue-42"}} = message
    assert %{"acked" => true} = Messages.ack_message!(c, %{id: id})
    assert %{"message" => nil} = Messages.receive_message!(c, %{})
  end

  # CodeRabbit on 481d253f7: a lease ends, and 0 is no lease.
  test "a lease that ends puts the message back, for a receive that waits", %{
    mock: mock,
    client: c
  } do
    Mock.deliver(mock, %{payload: %{role: "ROLE_USER", parts: [%{text: "retry me"}]}})
    assert %{"message" => %{"id" => id}} = Messages.receive_message!(c, %{lease_s: 1})
    assert %{"message" => nil} = Messages.receive_message!(c, %{})

    # Waiting since before the lease ends: gets it once it does.
    assert %{"message" => %{"id" => ^id}} =
             Messages.receive_message!(c, %{timeout_s: 5, lease_s: 0})

    # Taken with no lease: gone for good, nothing to acknowledge.
    assert %{"acked" => false} = Messages.ack_message!(c, %{id: id})
    Process.sleep(1100)
    assert %{"message" => nil} = Messages.receive_message!(c, %{})
  end

  test "an ack after the lease ended finds nothing to remove", %{mock: mock, client: c} do
    Mock.deliver(mock, %{payload: %{role: "ROLE_USER", parts: [%{text: "slow"}]}})
    assert %{"message" => %{"id" => id}} = Messages.receive_message!(c, %{lease_s: 1})
    Process.sleep(1100)
    assert %{"acked" => false} = Messages.ack_message!(c, %{id: id})
    assert %{"message" => %{"id" => ^id}} = Messages.receive_message!(c, %{})
  end

  test "a receive waits for a message that comes later", %{mock: mock, client: c} do
    task = Task.async(fn -> Messages.receive_message!(c, %{types: ["agent"], timeout_s: 5}) end)
    Process.sleep(50)
    Mock.deliver(mock, %{payload: %{role: "ROLE_USER", parts: [%{text: "later"}]}})
    assert %{"message" => %{"payload" => %{"parts" => [%{"text" => "later"}]}}} = Task.await(task)
  end

  test "a message sent shows in sent/1, and one to this machine arrives", %{mock: mock, client: c} do
    payload = %{role: "ROLE_USER", parts: [%{text: "hi"}]}

    assert_conforms(
      "sendMessage",
      Messages.send_message(c, %{to: "reviewer", type: "agent", payload: payload})
    )

    Messages.send_message!(c, %{to: "issue-42", type: "agent", payload: payload})

    assert [%{"to" => "reviewer"}, %{"to" => "issue-42"}] = Mock.sent(mock)
    assert %{"message" => %{"from" => "issue-42"}} = Messages.receive_message!(c, %{})
  end

  test "schedules", %{client: c} do
    payload = %{role: "ROLE_USER", parts: [%{text: "standup"}]}

    s =
      assert_conforms(
        "createSchedule",
        Messages.create_schedule(c, %{cron: "0 9 * * *", payload: payload})
      )

    assert %{"schedules" => [%{"id" => id}]} = Messages.list_schedules!(c)
    assert id == s["id"]

    assert {:error, %{code: "invalid"}} =
             Messages.create_schedule(c, %{in_s: 5, cron: "* * * * *", payload: payload})

    assert %{"id" => ^id} = Messages.cancel_schedule!(c, id)
  end

  # CodeRabbit on 481d253f7: a null time is no time.
  test "a schedule's null times count as unset", %{client: c} do
    payload = %{role: "ROLE_USER", parts: [%{text: "later"}]}

    assert {:error, %{code: "invalid"}} =
             Messages.create_schedule(c, %{in_s: nil, payload: payload})

    assert %{"next_at" => next} =
             Messages.create_schedule!(c, %{in_s: 5, at: nil, cron: nil, payload: payload})

    assert next != nil
  end

  test "topics: a publish reaches a matching subscription", %{client: c} do
    assert %{"created" => true} = Topics.create_topic!(c, %{name: "space/build/done"})

    assert_conforms(
      "subscribe",
      Topics.subscribe(c, %{filter: "space/build/#", reason: "wait", once: true})
    )

    assert %{"delivered" => 1} =
             Topics.publish!(c, %{topic: "space/build/done", payload: %{ok: true}})

    # The payload the socket API gives a subscriber (CodeRabbit on 481d253f7).
    assert %{"message" => %{"type" => "topic", "payload" => payload}} =
             Messages.receive_message!(c, %{types: ["topic"]})

    assert %{
             "topic" => "space/build/done",
             "by" => %{"kind" => "machine", "name" => "issue-42"},
             "at" => at,
             "subscription" => %{"filter" => "space/build/#", "reason" => "wait"},
             "data" => %{"ok" => true}
           } = payload

    assert {:ok, _, _} = DateTime.from_iso8601(at)

    assert %{"subscriptions" => []} = Topics.list_subscriptions!(c)
    assert %{"topic" => "space/build/done"} = Topics.delete_topic!(c, "space/build/done")
  end

  test "machines, forks, checkpoints and meta", %{client: c} do
    vm =
      assert_conforms("createMachine", Machines.create_machine(c, %{name: "web-dev", vcpus: 4}))

    assert vm["vcpus"] == 4
    assert {:error, %{status: 409}} = Machines.create_machine(c, %{name: "web-dev"})

    assert_conforms("forkMachine", Machines.fork_machine(c, "web-dev", %{name: "web-dev-2"}))
    assert_conforms("sleepMachine", Machines.sleep_machine(c, "web-dev"))
    assert %{"state" => "sleeping"} = Machines.get_machine!(c, "web-dev")

    cp =
      assert_conforms(
        "createCheckpoint",
        Machines.create_checkpoint(c, %{name: "before", tags: ["good"]})
      )

    assert %{"tags" => ["good"]} = cp
    assert %{"deleted" => "before"} = Machines.delete_checkpoint!(c, "good")

    # A created machine's checkpoints: listed with `machines=created`, deleted by name
    # (a tag finds only this machine's own).
    assert_conforms(
      "checkpointMachine",
      Machines.checkpoint_machine(c, "web-dev", %{checkpoint: "web-base", tags: ["base"]})
    )

    assert %{"checkpoints" => [%{"checkpoint" => "web-base", "vm" => "web-dev"}]} =
             assert_conforms(
               "listCheckpoints",
               Machines.list_checkpoints(c, %{machines: "created", tag: "base"})
             )

    assert %{"checkpoints" => []} = Machines.list_checkpoints!(c)
    assert {:error, %{code: "not_found"}} = Machines.delete_checkpoint(c, "base")
    assert %{"deleted" => "web-base"} = Machines.delete_checkpoint!(c, "web-base")
    assert %{"checkpoints" => []} = Machines.list_checkpoints!(c, %{machines: "created"})

    assert %{"vm" => "issue-7", "hot" => false} =
             assert_conforms(
               "createFork",
               Machines.create_fork(c, %{
                 name: "issue-7",
                 payload: %{role: "ROLE_USER", parts: [%{text: "go"}]}
               })
             )

    assert_conforms("setMeta", Meta.set_meta(c, %{set: %{"role" => "builder"}}))
    assert {:error, %{code: "invalid"}} = Meta.set_meta(c, %{set: %{"space/state" => "x"}})

    assert %{"vms" => [%{"vm" => "issue-42"}]} =
             Meta.query_machines!(c, %{selector: "role=builder"})

    assert %{"vms" => vms} = Meta.query_machines!(c, %{selector: "!role"})
    assert "web-dev" in Enum.map(vms, & &1["vm"])

    assert %{"state" => "deleting"} = Machines.delete_machine!(c, "web-dev")
  end

  test "agents: a mode is kept, generic without one, and a coordinator refused", %{client: c} do
    assert %{"mode" => "generic"} =
             assert_conforms("createAgent", Agents.create_agent(c, %{name: "helper"}))

    assert %{"mode" => "worker"} = Agents.create_agent!(c, %{name: "builder", mode: "worker"})
    assert %{"mode" => "worker"} = Agents.update_agent!(c, "helper", %{mode: "worker"})
    assert %{"mode" => "worker"} = Agents.update_agent!(c, "helper", %{role: "tests"})

    assert {:error, %{code: "invalid"}} =
             Agents.create_agent(c, %{name: "lead", mode: "coordinator"})

    assert {:error, %{code: "invalid"}} =
             Agents.update_agent(c, "helper", %{mode: "coordinator"})

    modes = for a <- Agents.list_agents!(c)["agents"], do: {a["name"], a["mode"]}
    assert {"helper", "worker"} in modes
    refute List.keymember?(modes, "lead", 0)
  end

  test "buckets: put, list, get, remove", %{client: c} do
    assert_conforms(
      "createBucket",
      Buckets.create_bucket(c, %{name: "site", visibility: "public"})
    )

    file = announce("index.html", "0123456789")

    assert %{"files" => [%{"status" => "upload", "upload_url" => url}]} =
             Buckets.put_bucket_files!(c, "site", %{files: [file]})

    # Announced again before its bytes arrived: still to upload, as on the platform.
    assert %{"files" => [%{"status" => "upload"}]} =
             Buckets.put_bucket_files!(c, "site", %{files: [file]})

    put!(c, url, "0123456789")

    assert %{"files" => [%{"status" => "stored"}]} =
             Buckets.put_bucket_files!(c, "site", %{files: [file]})

    assert_conforms("listBucketFiles", Buckets.list_bucket_files(c, "site", %{}))

    got =
      assert_conforms(
        "getBucketFiles",
        Buckets.get_bucket_files(c, "site", %{paths: ["index.html"]})
      )

    assert %{"objects" => [%{"download_url" => _}]} = got
    assert %{"removed" => 1} = Buckets.remove_bucket_files!(c, "site", %{prefix: ""})
  end

  # A project using the library found that an upload's bytes were dropped and every
  # download answered "null": the mock kept only what putBucketFiles announced.
  test "buckets keep the bytes uploaded through the proxy and serve them", %{client: c} do
    Buckets.create_bucket!(c, %{name: "files", visibility: "private"})

    contents = %{
      "notes.txt" => "plain text\n",
      "backup.tar.gz" => :zlib.gzip(:crypto.strong_rand_bytes(2048)),
      "state.json" => ~s({"version": 3, "items": [1, 2]})
    }

    files = for {path, bytes} <- contents, do: announce(path, bytes)
    answers = Buckets.put_bucket_files!(c, "files", %{files: files})["files"]

    for %{"path" => path, "status" => "upload", "upload_url" => url} <- answers do
      assert %{"object" => %{"path" => ^path, "sha256" => sha, "size" => size}} =
               assert_conforms("uploadThroughProxy", put(c, url, contents[path]))

      assert sha == sha256(contents[path])
      assert size == byte_size(contents[path])
    end

    got = Buckets.get_bucket_files!(c, "files", %{paths: Map.keys(contents)})["objects"]
    assert length(got) == 3

    for %{"path" => path, "sha256" => sha, "size" => size, "download_url" => url} <- got do
      bytes = Files.download_through_proxy!(c, %{x_upload_url: url})
      assert bytes == contents[path]
      assert sha256(bytes) == sha
      assert byte_size(bytes) == size
    end

    # The same bytes under another path are stored already, by content.
    assert %{"files" => [%{"status" => "stored"}]} =
             Buckets.put_bucket_files!(c, "files", %{
               files: [announce("copy.txt", contents["notes.txt"])]
             })

    assert [%{"download_url" => url}] =
             Buckets.get_bucket_files!(c, "files", %{paths: ["copy.txt"]})["objects"]

    assert Files.download_through_proxy!(c, %{x_upload_url: url}) == contents["notes.txt"]
  end

  test "a bucket upload or download is refused as the platform refuses it", %{client: c} do
    Buckets.create_bucket!(c, %{name: "files", visibility: "private"})
    file = announce("a.txt", "the bytes")

    assert %{"files" => [%{"upload_url" => url}]} =
             Buckets.put_bucket_files!(c, "files", %{files: [file]})

    # Other bytes of the announced size, then another size.
    assert {:error, %SpaceEnv.Error{status: 400, code: "digest_mismatch"}} =
             put(c, url, "the bytez")

    assert {:error, %SpaceEnv.Error{status: 400, code: "bad_request"}} = put(c, url, "short")

    assert {:error, %SpaceEnv.Error{status: 401, code: "invalid_lease"}} =
             put(c, "http://169.254.42.1/b/not-a-lease", "the bytes")

    # Announced but never uploaded: listed, but its bytes are not there.
    assert [%{"download_url" => download}] =
             Buckets.get_bucket_files!(c, "files", %{paths: ["a.txt"]})["objects"]

    assert {:error, %SpaceEnv.Error{status: 404, code: "not_found"}} =
             Files.download_through_proxy(c, %{x_upload_url: download})

    # An upload lease does not read, nor a download one write.
    assert {:error, %SpaceEnv.Error{status: 401, code: "invalid_lease"}} =
             Files.download_through_proxy(c, %{x_upload_url: url})

    assert {:error, %SpaceEnv.Error{status: 401, code: "invalid_lease"}} =
             put(c, download, "the bytes")

    # Uploaded after all, the earlier download URL reads it.
    assert {:ok, _} = put(c, url, "the bytes")
    assert Files.download_through_proxy!(c, %{x_upload_url: download}) == "the bytes"
  end

  defp announce(path, bytes), do: %{path: path, sha256: sha256(bytes), size: byte_size(bytes)}

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp put(c, url, bytes), do: Files.upload_through_proxy(c, %{x_upload_url: url, body: bytes})

  defp put!(c, url, bytes), do: {:ok, _} = put(c, url, bytes)

  test "credentials", %{client: c} do
    assert %{"value_b64" => b64} = Credentials.get_credential!(c, "DB_PASSWORD")
    assert Base.decode64!(b64) == "pw"

    req =
      assert_conforms(
        "requestCredential",
        Credentials.request_credential(c, "GITHUB_TOKEN", %{reason: "push"})
      )

    assert %{"request" => %{"id" => id, "status" => "open"}} = req

    assert %{"request" => %{"status" => "cancelled"}} =
             Credentials.cancel_credential_request!(c, "GITHUB_TOKEN", %{reason: "not needed"})

    assert {:error, %{status: 404}} =
             Credentials.cancel_credential_request(c, id, %{reason: "again"})

    pair =
      assert_conforms(
        "requestCredential",
        Credentials.request_credential(c, "CLIENT_ID", %{
          reason: "sign in with Google",
          fields: [%{name: "CLIENT_ID", label: "Client ID"}, %{name: "CLIENT_SECRET"}]
        })
      )

    assert %{"request" => %{"fields" => [%{"label" => "Client ID"}, second]}} = pair
    assert second["placeholder"] == "asp_env_CLIENT_SECRET"

    # Cancelled by any of its names, as in the region.
    assert %{"request" => %{"status" => "cancelled", "name" => "CLIENT_ID"}} =
             Credentials.cancel_credential_request!(c, "CLIENT_SECRET", %{reason: "not needed"})
  end

  test "a credential request that shares only some names with an open one is refused", %{
    client: c
  } do
    ask = fn [first | _] = names ->
      Credentials.request_credential(c, first, %{
        reason: "sign in",
        fields: if(length(names) > 1, do: Enum.map(names, &%{name: &1}), else: [])
      })
    end

    assert {:ok, %{"request" => %{"id" => id}}} = ask.(["A", "B"])

    for names <- [["C", "B"], ["B"], ["A", "B", "C"]] do
      assert {:error, %{status: 400, code: "invalid", message: message}} = ask.(names)
      assert message =~ id
    end

    # The same set, in any order, is the open request; a disjoint one is its own.
    assert {:ok, %{"request" => %{"id" => ^id}}} = ask.(["B", "A"])
    assert {:ok, %{"request" => %{"id" => other}}} = ask.(["C", "D"])
    assert other != id

    Credentials.cancel_credential_request!(c, id, %{reason: "not needed"})
    assert {:ok, _} = ask.(["B"])
  end

  test "services and wakelocks", %{client: c} do
    svc =
      assert_conforms(
        "createService",
        Services.create_service(c, "web", %{argv: ["mix", "phx.server"]})
      )

    assert svc["running"]
    assert %{"stopped" => true} = Services.stop_service!(c, "web")
    assert %{"restarts" => 1} = Services.restart_service!(c, "web")
    assert "" == Services.get_service_logs!(c, "web", %{lines: 10})

    assert %{"wakelocks" => [%{"name" => "build"}]} =
             Identity.acquire_wakelock!(c, %{name: "build"})

    assert %{"wakelocks" => [_]} = assert_conforms("getStatus", Identity.get_status(c))
    assert {:error, %{code: "invalid"}} = Identity.acquire_wakelock(c, %{name: "x", for_s: 9999})
  end
end
