defmodule SpaceEnv.Mock.Handlers do
  @moduledoc """
  What `SpaceEnv.Mock` answers. Operations with state:

    * Identity: `whoami`, `reportEvent`, `getStatus`, `acquireWakelock`, `listWakelocks`,
      `releaseWakelock`.
    * Messages: `sendMessage` (a message to this machine itself lands in its inbox),
      `receiveMessage` (long polls and leases), `ackMessage`, `listWaitingMessages`,
      `createFork`, `createSchedule`, `listSchedules`, `cancelSchedule`.
    * Topics: `createTopic`, `listTopics`, `deleteTopic`, `publish` (to this machine's own
      subscriptions), `subscribe`, `listSubscriptions`, `unsubscribe`.
    * Machines: machines this one created, its forks and checkpoints, and theirs.
    * Meta: `getOwnMeta`, `getMeta`, `setMeta`, `unsetMeta`, `queryMachines`.
    * Agents: `listAgents`, `createAgent`, `updateAgent`, `deleteAgent`.
    * Buckets: buckets and their files (`putBucketFiles` records a file's metadata at
      once). An upload through the proxy (`uploadThroughProxy` to a `putBucketFiles`
      `upload_url`) keeps its bytes, checked against the announced size and SHA-256; a
      download (`downloadThroughProxy` from a `getBucketFiles` `download_url`) serves them.
    * Credentials: `listCredentials`, `getCredential`, `captureCredential`,
      `requestCredential`, `waitCredentialRequest`, `cancelCredentialRequest`.
    * WebPortal: invites, sign-up links and accounts.
    * Services: every operation (nothing runs; the state says what would).

  The operations in `example_only/0` answer their example from the spec, with no state.
  Any other operation the mock doesn't handle answers `501 not_mocked`, never an example
  unnoticed: `SpaceEnv.SpecTest` fails on an operation that is neither handled nor listed.

  Answers are built from the spec's examples with the state's values put in, so they keep
  the spec's shape.
  """

  alias SpaceEnv.Spec

  @upload_proxy "http://169.254.42.1"

  @doc false
  def initial_state(opts) do
    vm = Keyword.get(opts, :vm, "dev-1")
    vm_id = uuid()

    %{
      vm: vm,
      vm_id: vm_id,
      space: Keyword.get(opts, :space, "demo"),
      org: Keyword.get(opts, :org, "acme"),
      grants: Keyword.get(opts, :grants),
      inbox: [],
      leased: %{},
      waiters: [],
      sent: [],
      events: [],
      schedules: %{},
      topics: %{},
      subscriptions: %{},
      wakelocks: %{},
      meta: %{vm => %{"space/state" => "running", "space/created_at" => now()}},
      machines: %{},
      forks: %{},
      checkpoints: [],
      machine_checkpoints: [],
      agents: %{},
      buckets: %{},
      objects: %{},
      # Per bucket, the bytes uploaded, by SHA-256: %{bucket => %{sha256 => bytes}}.
      blobs: %{},
      # The upload proxy's bucket tokens: %{token => {:put | :get, lease}}.
      bucket_leases: %{},
      served_bucket: nil,
      secrets: opts |> Keyword.get(:secrets, %{}) |> Map.new(&secret/1),
      credential_requests: %{},
      services: %{},
      invites: %{},
      web_portal_users:
        opts |> Keyword.get(:web_portal_users, []) |> Map.new(&{&1["sub"] || &1[:sub], &1}),
      web_portal_dir: nil
    }
  end

  defp secret({name, %{} = s}) do
    {to_string(name),
     %{value: s[:value] || s["value"], guest_readable: Map.get(s, :guest_readable, true)}}
  end

  defp secret({name, value}), do: {to_string(name), %{value: value, guest_readable: true}}

  # The operations that answer their spec example, with no state of their own.
  @example_only ~w(
    attachTools getTools getToolsPeer releaseTools setToolsKey moveAgent
    createArtifactRequest createArtifactUpload createShareRequest
    createBucketUploadUrl requestThroughProxy
    createRepo createSpaceRepo deleteRepo listRepos renameRepo
    getForgeConnection listForgeRepos getGitCredential getSubscriptionUsage
    sendWebPortalMail
    workflowAsk workflowCheck workflowDone workflowItemDelete workflowItemLink
    workflowItemList workflowItemPut workflowMerge workflowRuns workflowShow workflowStart
    workflowStatus
  )

  @doc """
  The operations the mock answers with their example from the spec, keeping no state.
  """
  @spec example_only() :: [String.t()]
  def example_only, do: @example_only

  @doc false
  # {:reply, status, body, state} | {:wait, ms, waiter, state}
  def handle(op, req, state) do
    case do_handle(op, req, state) do
      :unhandled when op in @example_only -> {:reply, 200, tpl(op), state}
      :unhandled -> error(501, "not_mocked", "the mock has no answer for #{op}", state)
      reply -> reply
    end
  end

  @doc false
  # Whether the mock has a handler of its own for the operation and request.
  def handles?(op, req, state), do: do_handle(op, req, state) != :unhandled

  # --- Identity -------------------------------------------------------------------------

  defp do_handle("whoami", _req, s) do
    body =
      tpl("whoami")
      |> Map.merge(%{
        "vm" => s.vm,
        "vm_id" => s.vm_id,
        "org" => s.org,
        "git_org" => s.org,
        "space" => s.space,
        "project" => s.space
      })

    ok(if(s.grants, do: Map.put(body, "grants", s.grants), else: body), s)
  end

  defp do_handle("reportEvent", %{body: body}, s) do
    if body["level"] in ~w(info warning error) do
      ok(%{}, %{s | events: [body | s.events]})
    else
      invalid("level must be info, warning or error", s)
    end
  end

  defp do_handle("getStatus", _req, s) do
    ok(Map.merge(tpl("getStatus"), %{"wakelocks" => wakelocks(s)}), s)
  end

  defp do_handle("acquireWakelock", %{body: body}, s) do
    for_s = body["for_s"] || 900

    if for_s in 1..3600 do
      expires = now(for_s)
      s = put_in(s.wakelocks[body["name"]], expires)
      ok(%{"wakelocks" => wakelocks(s)}, s)
    else
      invalid("for_s must be between 1 and 3600", s)
    end
  end

  defp do_handle("listWakelocks", _req, s), do: ok(%{"wakelocks" => wakelocks(s)}, s)

  defp do_handle("releaseWakelock", %{path: %{"name" => name}}, s) do
    s = %{s | wakelocks: Map.delete(s.wakelocks, name)}
    ok(%{"wakelocks" => wakelocks(s)}, s)
  end

  # --- Messages -------------------------------------------------------------------------

  defp do_handle("sendMessage", %{body: body}, s) do
    channel? = String.starts_with?(body["type"] || "", "channel.")

    cond do
      not channel? and is_nil(body["to"]) ->
        invalid("to is required (except for channel.* messages)", s)

      true ->
        message =
          envelope(%{
            "type" => body["type"],
            "from" => s.vm,
            "from_kind" => "vm",
            "to" => body["to"] || "channel",
            "qos" => body["qos"] || "notify",
            "payload" => body["payload"]
          })

        s = %{s | sent: [message | s.sent]}

        if body["to"] == s.vm do
          {_, s} = deliver(message, s)
          ok(message, SpaceEnv.Mock.wake_waiters(s))
        else
          ok(message, s)
        end
    end
  end

  defp do_handle("receiveMessage", %{body: body}, s) do
    waiter = %{
      kind: :receive,
      types: body["types"] || [],
      context: body["context"],
      lease_s: body["lease_s"]
    }

    case try_wait(waiter, s) do
      {:ok, 200, answer, s} ->
        {:reply, 200, answer, s}

      :wait ->
        case min(body["timeout_s"] || 0, 60) do
          0 -> ok(%{"message" => nil}, s)
          t -> {:wait, t * 1000, waiter, s}
        end
    end
  end

  defp do_handle("ackMessage", %{body: %{"id" => id}}, s) do
    s = expire_leases(s)
    ok(%{"acked" => Map.has_key?(s.leased, id)}, %{s | leased: Map.delete(s.leased, id)})
  end

  defp do_handle("listWaitingMessages", %{query: q}, s) do
    older = q |> Map.get("older_than_s", "0") |> String.to_integer()
    cutoff = DateTime.add(DateTime.utc_now(), -older)

    waiting =
      Enum.filter(s.inbox, fn m ->
        {:ok, at, _} = DateTime.from_iso8601(m["sent_at"])
        DateTime.compare(at, cutoff) != :gt
      end)

    ok(%{"messages" => waiting}, s)
  end

  defp do_handle("createFork", %{body: body}, s) do
    name = body["name"]

    if Map.has_key?(s.forks, name) or Map.has_key?(s.machines, name) do
      error(409, "already_exists", "a machine #{name} exists", s)
    else
      fork = %{
        "vm" => name,
        "vm_id" => uuid(),
        "state" => "running",
        "created_at" => now(),
        "forks" => 0
      }

      message =
        envelope(%{
          "type" => "agent",
          "from" => s.vm,
          "from_kind" => "vm",
          "to" => name,
          "qos" => "notify",
          "payload" => body["payload"]
        })

      answer =
        Map.merge(tpl("createFork"), %{
          "vm" => name,
          "vm_id" => fork["vm_id"],
          "checkpoint" => "fork-#{name}",
          "context" => name,
          "hot" => body["hot"] == true
        })

      s = %{s | forks: Map.put(s.forks, name, fork), sent: [message | s.sent]}
      ok(answer, put_in(s.meta[name], %{"space/state" => "running"}))
    end
  end

  defp do_handle("createSchedule", %{body: body}, s) do
    # A null time is no time (the schema lets each be null).
    case Enum.filter(~w(at in_s cron), &(body[&1] != nil)) do
      [when_] ->
        schedule =
          Map.merge(tpl("createSchedule"), %{
            "id" => uuid(),
            "cron" => body["cron"],
            "next_at" => next_at(when_, body),
            "qos" => body["qos"] || "notify",
            "context" => get_in(body, ["payload", "contextId"]),
            "label" => body["label"],
            "description" => body["description"],
            "fired" => 0,
            "last_fired_at" => nil,
            "created_at" => now(),
            "payload" => body["payload"]
          })

        ok(schedule, put_in(s.schedules[schedule["id"]], schedule))

      _ ->
        invalid("give exactly one of at, in_s and cron", s)
    end
  end

  defp do_handle("listSchedules", _req, s),
    do: ok(%{"schedules" => sorted(s.schedules, "created_at")}, s)

  defp do_handle("cancelSchedule", %{path: %{"id" => id}}, s) do
    if Map.has_key?(s.schedules, id),
      do: ok(%{"id" => id}, %{s | schedules: Map.delete(s.schedules, id)}),
      else: not_found("no schedule #{id}", s)
  end

  # --- Topics ---------------------------------------------------------------------------

  defp do_handle("createTopic", %{body: %{"name" => name}}, s) do
    cond do
      not String.starts_with?(name, "space/") ->
        invalid("a topic this machine creates starts with space/", s)

      topic = s.topics[name] ->
        ok(Map.put(topic, "created", false), s)

      true ->
        topic = %{"topic" => name, "owner" => s.vm, "created_at" => now()}
        ok(Map.put(topic, "created", true), put_in(s.topics[name], topic))
    end
  end

  defp do_handle("listTopics", %{query: q}, s) do
    topics =
      s.topics
      |> Map.values()
      |> Enum.filter(&(is_nil(q["filter"]) or topic_match?(q["filter"], &1["topic"])))
      |> Enum.sort_by(& &1["topic"])

    ok(%{"topics" => topics}, s)
  end

  defp do_handle("deleteTopic", %{path: %{"name" => name}}, s) do
    if Map.has_key?(s.topics, name) do
      ended = Enum.count(s.subscriptions, fn {f, _} -> topic_match?(f, name) end)

      ok(
        Map.merge(tpl("deleteTopic"), %{"topic" => name, "ended" => ended}),
        %{s | topics: Map.delete(s.topics, name)}
      )
    else
      not_found("no topic #{name}", s)
    end
  end

  defp do_handle("publish", %{body: %{"topic" => topic, "payload" => payload}}, s) do
    matching = for {f, sub} <- s.subscriptions, topic_match?(f, topic), do: sub

    s =
      Enum.reduce(matching, s, fn sub, s ->
        message =
          envelope(%{
            "type" => "topic",
            "from" => s.vm,
            "from_kind" => "vm",
            "to" => s.vm,
            "qos" => sub["qos"],
            # The socket API's shape. Unlike the platform, the mock delivers to the
            # publisher too: it is the only machine there is.
            "payload" => %{
              "topic" => topic,
              "by" => %{"kind" => "machine", "name" => s.vm},
              "at" => now(),
              "subscription" => %{"filter" => sub["filter"], "reason" => sub["reason"]},
              "data" => payload
            }
          })

        {_, s} = deliver(message, s)
        sub = %{sub | "delivered" => sub["delivered"] + 1, "last_delivered_at" => now()}

        if sub["once"],
          do: %{s | subscriptions: Map.delete(s.subscriptions, sub["filter"])},
          else: put_in(s.subscriptions[sub["filter"]], sub)
      end)

    ok(
      %{"topic" => topic, "delivered" => length(matching), "dropped" => 0},
      SpaceEnv.Mock.wake_waiters(s)
    )
  end

  defp do_handle("subscribe", %{body: body}, s) do
    sub = %{
      "filter" => body["filter"],
      "reason" => body["reason"],
      "qos" => body["qos"] || "notify",
      "once" => body["once"] == true,
      "created_at" => now(),
      "delivered" => 0,
      "dropped" => 0,
      "last_delivered_at" => nil
    }

    ok(sub, put_in(s.subscriptions[sub["filter"]], sub))
  end

  defp do_handle("listSubscriptions", _req, s),
    do: ok(%{"subscriptions" => sorted(s.subscriptions, "created_at")}, s)

  defp do_handle("unsubscribe", %{query: %{"filter" => f}}, s) do
    if Map.has_key?(s.subscriptions, f),
      do: ok(%{"filter" => f}, %{s | subscriptions: Map.delete(s.subscriptions, f)}),
      else: not_found("no subscription #{f}", s)
  end

  defp do_handle("unsubscribe", _req, s), do: invalid("filter is required", s)

  # --- Machines -------------------------------------------------------------------------

  defp do_handle("listMachines", _req, s),
    do: ok(%{"vms" => sorted(s.machines, "created_at")}, s)

  defp do_handle("createMachine", %{body: body}, s) do
    name = body["name"]

    if Map.has_key?(s.machines, name) or name == s.vm do
      error(409, "already_exists", "a machine #{name} exists", s)
    else
      vm =
        Map.merge(tpl("getMachine"), %{
          "vm" => name,
          "vm_id" => uuid(),
          "state" => if(body["start"] == false, do: "stopped", else: "running"),
          "vcpus" => body["vcpus"] || 2,
          "mem_mib" => body["mem_mib"] || 2048,
          "disk_gib" => body["disk_gib"] || 10,
          "label" => "",
          "created_by" => "vm:#{s.vm_id}",
          "created_at" => now()
        })

      s = put_in(s.machines[name], vm)
      ok(vm, put_in(s.meta[name], %{"space/state" => vm["state"], "space/created_at" => now()}))
    end
  end

  defp do_handle("getMachine", req, s), do: with_machine(req, s, &ok(&1, s))

  defp do_handle("updateMachine", %{body: body} = req, s) do
    with_machine(req, s, fn vm ->
      vm = Map.merge(vm, Map.take(body, ["label"]))
      ok(vm, put_in(s.machines[vm["vm"]], vm))
    end)
  end

  defp do_handle("deleteMachine", req, s) do
    with_machine(req, s, fn vm ->
      ok(
        %{vm | "state" => "deleting"},
        %{s | machines: Map.delete(s.machines, vm["vm"]), meta: Map.delete(s.meta, vm["vm"])}
      )
    end)
  end

  defp do_handle(op, req, s) when op in ~w(sleepMachine wakeMachine) do
    state = if op == "sleepMachine", do: "sleeping", else: "running"

    with_machine(req, s, fn vm ->
      vm = %{vm | "state" => state}
      ok(vm, put_in(s.machines[vm["vm"]], vm))
    end)
  end

  defp do_handle("resizeMachine", %{body: body} = req, s) do
    with_machine(req, s, fn vm ->
      vm = Map.merge(vm, Map.take(body, ~w(vcpus mem_mib disk_gib)))
      ok(vm, put_in(s.machines[vm["vm"]], vm))
    end)
  end

  defp do_handle("forkMachine", %{body: body} = req, s) do
    with_machine(req, s, fn vm ->
      name = body["name"]

      if Map.has_key?(s.machines, name) do
        error(409, "already_exists", "a machine #{name} exists", s)
      else
        fork =
          Map.merge(vm, %{
            "vm" => name,
            "vm_id" => uuid(),
            "created_at" => now(),
            "checkpoint" => "fork-#{name}",
            "forked_from" => vm["vm"],
            "hot" => body["hot"] == true
          })

        ok(fork, put_in(s.machines[name], Map.drop(fork, ~w(checkpoint forked_from hot))))
      end
    end)
  end

  defp do_handle("checkpointMachine", %{body: body} = req, s) do
    with_machine(req, s, fn vm ->
      cp =
        checkpoint(body["checkpoint"], body["tags"] || [])
        |> Map.merge(%{"vm" => vm["vm"], "vm_deleted" => false})

      ok(cp, %{s | machine_checkpoints: s.machine_checkpoints ++ [cp]})
    end)
  end

  defp do_handle("resizeSelf", %{body: body}, s) do
    from = %{"vcpus" => 2, "mem_mib" => 2048, "disk_gib" => 10}

    ok(
      Map.merge(tpl("resizeSelf"), %{
        "vm" => s.vm,
        "vm_id" => s.vm_id,
        "from" => from,
        "to" => Map.merge(from, Map.take(body, ~w(vcpus mem_mib disk_gib)))
      }),
      s
    )
  end

  defp do_handle("listForks", _req, s), do: ok(%{"forks" => sorted(s.forks, "created_at")}, s)

  defp do_handle("deleteFork", %{path: %{"name" => name}}, s) do
    if Map.has_key?(s.forks, name),
      do: ok(%{"deleted" => [name]}, %{s | forks: Map.delete(s.forks, name)}),
      else: not_found("no fork #{name}", s)
  end

  # `machines=created`: the checkpoints of the machines this one created, else its own.
  defp do_handle("listCheckpoints", req, s) do
    q = Map.get(req, :query, %{})
    cps = if q["machines"] == "created", do: s.machine_checkpoints, else: s.checkpoints
    ok(%{"checkpoints" => Enum.filter(cps, &(is_nil(q["tag"]) or q["tag"] in &1["tags"]))}, s)
  end

  defp do_handle("createCheckpoint", %{body: body}, s) do
    tags = body["tags"] || []
    others = if body["unique"], do: untag(s.checkpoints, tags), else: s.checkpoints
    cp = checkpoint(body["name"], tags)
    ok(cp, %{s | checkpoints: others ++ [cp]})
  end

  defp do_handle("tagCheckpoint", %{path: %{"checkpoint" => name}, body: body}, s) do
    case find_checkpoint(s.checkpoints, name) do
      {:ok, cp} ->
        add = body["add"] || []
        others = s.checkpoints |> List.delete(cp)
        others = if body["unique"], do: untag(others, add), else: others
        tags = Enum.uniq((cp["tags"] -- (body["remove"] || [])) ++ add)
        cp = %{cp | "tags" => tags}
        ok(cp, %{s | checkpoints: others ++ [cp]})

      {:error, why} ->
        not_found(why, s)
    end
  end

  # One of this machine's own (by name or tag), else one of a machine it created (by name).
  defp do_handle("deleteCheckpoint", %{path: %{"checkpoint" => name}}, s) do
    case {find_checkpoint(s.checkpoints, name),
          Enum.find(s.machine_checkpoints, &(&1["checkpoint"] == name))} do
      {{:ok, cp}, _} ->
        ok(%{"deleted" => cp["checkpoint"]}, %{s | checkpoints: List.delete(s.checkpoints, cp)})

      {{:error, "no checkpoint " <> _}, %{} = cp} ->
        ok(
          %{"deleted" => cp["checkpoint"]},
          %{s | machine_checkpoints: List.delete(s.machine_checkpoints, cp)}
        )

      {{:error, why}, _} ->
        not_found(why, s)
    end
  end

  # --- Meta -----------------------------------------------------------------------------

  defp do_handle("getOwnMeta", _req, s), do: ok(meta_answer(s, s.vm), s)

  defp do_handle("getMeta", %{path: %{"vm" => vm}}, s) do
    if Map.has_key?(s.meta, vm), do: ok(meta_answer(s, vm), s), else: not_found("no VM #{vm}", s)
  end

  defp do_handle("setMeta", %{body: %{"set" => set}}, s) do
    case Enum.find(Map.keys(set), &String.starts_with?(&1, "space/")) do
      nil ->
        s = update_in(s.meta[s.vm], &Map.merge(&1, set))
        ok(meta_answer(s, s.vm), s)

      key ->
        invalid("#{key}: keys under space/ are the platform's", s)
    end
  end

  defp do_handle("unsetMeta", %{body: %{"keys" => keys}}, s) do
    s = update_in(s.meta[s.vm], &Map.drop(&1, keys))
    ok(meta_answer(s, s.vm), s)
  end

  defp do_handle("queryMachines", %{query: q}, s) do
    terms = q |> Map.get("selector", "") |> String.split(",", trim: true)

    vms =
      for {vm, meta} <- Enum.sort(s.meta),
          Enum.all?(terms, &selector_match?(&1, meta)),
          do: %{"vm" => vm, "meta" => meta}

    ok(%{"vms" => vms}, s)
  end

  # --- Agents ---------------------------------------------------------------------------

  defp do_handle("listAgents", _req, s) do
    example = tpl("listAgents")
    ok(%{example | "agents" => [example["caller"] | Map.values(s.agents)]}, s)
  end

  defp do_handle("createAgent", %{body: body}, s) do
    caller = tpl("listAgents")["caller"]

    cond do
      body["mode"] == "coordinator" ->
        coordinator_refused(caller, s)

      Map.has_key?(s.agents, body["name"]) ->
        error(409, "already_exists", "an agent #{body["name"]} exists", s)

      true ->
        agent =
          Map.merge(caller, %{
            "id" => uuid(),
            "name" => body["name"],
            "kind" => "sub",
            "supervisor_id" => caller["id"],
            "role" => body["role"] || "",
            "description" => body["description"] || "",
            "harness" => body["harness"] || caller["harness"],
            "mode" => body["mode"] || "generic",
            "state" => "active",
            "generation" => 1
          })

        answer = if body["description"], do: Map.put(agent, "task", "sent"), else: agent
        ok(answer, put_in(s.agents[agent["name"]], agent))
    end
  end

  defp do_handle("updateAgent", %{path: %{"name" => name}, body: body}, s) do
    case s.agents[name] do
      nil ->
        not_found("no agent #{name} below this one", s)

      agent ->
        if body["mode"] == "coordinator" do
          coordinator_refused(tpl("listAgents")["caller"], s)
        else
          agent = Map.merge(agent, Map.take(body, ~w(role description mode state)))
          ok(agent, put_in(s.agents[name], agent))
        end
    end
  end

  defp do_handle("deleteAgent", %{path: %{"name" => name}}, s) do
    case s.agents[name] do
      nil ->
        not_found("no agent #{name} below this one", s)

      agent ->
        ok(%{"deleted" => [agent], "machines" => []}, %{s | agents: Map.delete(s.agents, name)})
    end
  end

  # --- Buckets --------------------------------------------------------------------------

  defp do_handle("listBuckets", _req, s),
    do: ok(%{"buckets" => sorted(s.buckets, "created_at")}, s)

  defp do_handle("createBucket", %{body: body}, s) do
    name = body["name"]

    if Map.has_key?(s.buckets, name) do
      error(409, "already_exists", "a bucket #{name} exists", s)
    else
      visibility = body["visibility"] || "private"

      bucket =
        Map.merge(tpl("createBucket"), %{
          "id" => uuid(),
          "name" => name,
          "visibility" => visibility,
          "max_bytes" => body["max_bytes"] || tpl("createBucket")["max_bytes"],
          "inline" => body["inline"] || [],
          "not_found" => "",
          "stored_bytes" => 0,
          "objects" => 0,
          "version" => 1,
          "public_url" => if(visibility == "public", do: "https://objects.example.com"),
          "created_at" => now(),
          "served_bytes_today" => 0
        })

      ok(bucket, %{
        s
        | buckets: Map.put(s.buckets, name, bucket),
          objects: Map.put(s.objects, name, %{})
      })
    end
  end

  defp do_handle("updateBucket", %{body: body} = req, s) do
    with_bucket(req, s, fn bucket ->
      bucket = Map.merge(bucket, Map.take(body, ~w(max_bytes inline not_found)))
      ok(bucket, put_in(s.buckets[bucket["name"]], bucket))
    end)
  end

  defp do_handle("deleteBucket", req, s) do
    with_bucket(req, s, fn %{"name" => name} ->
      ok(
        %{"deleted" => name},
        %{
          s
          | buckets: Map.delete(s.buckets, name),
            objects: Map.delete(s.objects, name),
            blobs: Map.delete(s.blobs, name)
        }
      )
    end)
  end

  defp do_handle("putBucketFiles", %{body: %{"files" => files}} = req, s) do
    with_bucket(req, s, fn %{"name" => name} ->
      {answers, {objects, leases}} =
        Enum.map_reduce(files, {s.objects[name], s.bucket_leases}, fn f, {objects, leases} ->
          type = f["content_type"] || content_type(f["path"])

          object = %{
            "path" => f["path"],
            "sha256" => f["sha256"],
            "size" => f["size"],
            "content_type" => type,
            "updated_at" => now()
          }

          # Stored once the bucket has these bytes, under any path (by content).
          if Map.has_key?(s.blobs[name] || %{}, f["sha256"]) do
            answer = %{"path" => f["path"], "status" => "stored", "content_type" => type}
            {answer, {Map.put(objects, f["path"], object), leases}}
          else
            token = "mock-#{uuid()}"
            lease = Map.put(Map.take(object, ~w(path sha256 size content_type)), "bucket", name)

            answer = %{
              "path" => f["path"],
              "status" => "upload",
              "content_type" => type,
              "upload_url" => "#{@upload_proxy}/b/#{token}"
            }

            {answer, {Map.put(objects, f["path"], object), Map.put(leases, token, {:put, lease})}}
          end
        end)

      s = %{bucket_objects(s, name, objects) | bucket_leases: leases}
      ok(%{"files" => answers}, s)
    end)
  end

  defp do_handle("listBucketFiles", %{body: body} = req, s) do
    with_bucket(req, s, fn %{"name" => name} ->
      ok(page(s.objects[name], body), s)
    end)
  end

  defp do_handle("getBucketFiles", %{body: body} = req, s) do
    with_bucket(req, s, fn %{"name" => name} ->
      objects = s.objects[name]

      answer =
        case body["paths"] do
          nil ->
            page(objects, body)

          paths ->
            case Enum.reject(paths, &Map.has_key?(objects, &1)) do
              [] -> %{"objects" => Enum.map(paths, &objects[&1])}
              [missing | _] -> {:missing, missing}
            end
        end

      case answer do
        {:missing, path} ->
          not_found("no file #{path} in #{name}", s)

        %{"objects" => list} = page ->
          {list, leases} =
            Enum.map_reduce(list, s.bucket_leases, fn object, leases ->
              token = "mock-#{uuid()}"
              lease = Map.put(Map.take(object, ~w(sha256 size content_type)), "bucket", name)

              {Map.put(object, "download_url", "#{@upload_proxy}/b/#{token}"),
               Map.put(leases, token, {:get, lease})}
            end)

          ok(%{page | "objects" => list}, %{s | bucket_leases: leases})
      end
    end)
  end

  defp do_handle("createBucketUrl", %{body: body} = req, s) do
    with_bucket(req, s, fn bucket ->
      case s.objects[bucket["name"]][body["path"]] do
        nil ->
          not_found("no file #{body["path"]} in #{bucket["name"]}", s)

        object ->
          ok(
            Map.merge(tpl("createBucketUrl"), %{
              "object" => object,
              "url" => "https://objects.example.com/#{bucket["name"]}/#{body["path"]}",
              "expires_at" => now(body["ttl_s"] || 3600)
            }),
            s
          )
      end
    end)
  end

  defp do_handle("removeBucketFiles", %{body: body} = req, s) do
    with_bucket(req, s, fn %{"name" => name} ->
      {gone, kept} =
        Enum.split_with(s.objects[name], fn {path, _} ->
          path in (body["paths"] || []) or
            (is_binary(body["prefix"]) and String.starts_with?(path, body["prefix"]))
        end)

      ok(%{"removed" => length(gone)}, bucket_objects(s, name, Map.new(kept)))
    end)
  end

  defp do_handle("serveBucket", %{body: body}, s) do
    name = body["name"]

    if is_nil(name) or Map.has_key?(s.buckets, name),
      do: ok(Map.merge(tpl("serveBucket"), %{"bucket" => name}), %{s | served_bucket: name}),
      else: not_found("no bucket #{name}", s)
  end

  # A bucket file's bytes through the upload proxy, answered as the platform's bucket
  # intake answers them. Other upload proxy URLs (artifacts, signed requests) answer the
  # spec's example.
  defp do_handle("uploadThroughProxy", %{body: bytes} = req, s) when is_binary(bytes) do
    case bucket_lease(req, s) do
      :other ->
        {:reply, 200, tpl("uploadThroughProxy"), s}

      {:put, %{"bucket" => name} = lease} ->
        digest = sha256(bytes)

        cond do
          not Map.has_key?(s.buckets, name) ->
            not_found("the bucket is gone", s)

          byte_size(bytes) != lease["size"] ->
            error(
              400,
              "bad_request",
              "the lease is for #{lease["size"]} bytes, not #{byte_size(bytes)}",
              s
            )

          digest != lease["sha256"] ->
            error(
              400,
              "digest_mismatch",
              "the content's SHA-256 is #{digest}, not #{lease["sha256"]} as announced",
              s
            )

          true ->
            object = Map.put(Map.delete(lease, "bucket"), "updated_at", now())
            blobs = Map.update(s.blobs, name, %{digest => bytes}, &Map.put(&1, digest, bytes))

            s =
              bucket_objects(
                %{s | blobs: blobs},
                name,
                Map.put(s.objects[name], object["path"], object)
              )

            {:reply, 201, %{"object" => object}, s}
        end

      _ ->
        error(401, "invalid_lease", "lease: not a bucket upload lease of this machine", s)
    end
  end

  defp do_handle("downloadThroughProxy", req, s) do
    case bucket_lease(req, s) do
      :other ->
        {:reply, 200, tpl("downloadThroughProxy"), s}

      {:get, %{"bucket" => name, "sha256" => sha, "size" => size} = lease} ->
        case get_in(s.blobs, [name, sha]) do
          bytes when byte_size(bytes) == size ->
            {:reply, 200, {:file, lease["content_type"], bytes}, s}

          _ ->
            not_found("the file is gone", s)
        end

      _ ->
        error(401, "invalid_lease", "lease: not a bucket read lease of this machine", s)
    end
  end

  # --- Credentials ----------------------------------------------------------------------

  defp do_handle("listCredentials", _req, s) do
    item = tpl("listCredentials")["secrets"] |> hd()

    secrets =
      for {name, sec} <- Enum.sort(s.secrets) do
        Map.merge(item, %{
          "name" => name,
          "guest_readable" => sec.guest_readable,
          "kind" => nil,
          "account" => nil
        })
      end

    ok(%{"secrets" => secrets}, s)
  end

  defp do_handle("getCredential", %{path: %{"name" => name}}, s) do
    case s.secrets[name] do
      nil ->
        not_found("no credential #{name}", s)

      %{guest_readable: false} ->
        error(403, "forbidden", "#{name} is not readable in the machine", s)

      %{value: value} ->
        ok(%{"value_b64" => Base.encode64(value)}, s)
    end
  end

  defp do_handle("captureCredential", %{path: %{"name" => name}, body: body}, s) do
    case Base.decode64(body["value_b64"]) do
      {:ok, value} ->
        s = put_in(s.secrets[name], %{value: value, guest_readable: false})
        ok(%{"name" => name, "kind" => body["kind"], "placeholder" => "asp_env_#{name}"}, s)

      :error ->
        invalid("value_b64 is not base64", s)
    end
  end

  defp do_handle("requestCredential", %{path: %{"name" => name}, body: body}, s) do
    names =
      case body["fields"] || [] do
        [] -> [name]
        fields -> Enum.map(fields, & &1["name"])
      end

    # As the region does: the same names (in any order) answer the open request, some of
    # them only are refused. Another `access` is a request of its own.
    near =
      Enum.filter(Map.values(s.credential_requests), fn r ->
        r["status"] == "open" and r["access"] == body["access"] and
          not MapSet.disjoint?(MapSet.new(request_names(r)), MapSet.new(names))
      end)

    case {Enum.find(near, &(Enum.sort(request_names(&1)) == Enum.sort(names))), near} do
      {nil, []} ->
        new_credential_request(name, body, s)

      {nil, [other | _]} ->
        invalid(
          "this machine has an open credential request (#{other["id"]}) for " <>
            "#{Enum.join(request_names(other), ", ")}: cancel it first",
          s
        )

      {same, _} ->
        ok(%{"request" => same}, s)
    end
  end

  defp do_handle("waitCredentialRequest", %{path: %{"id" => id}}, s) do
    case find_request(s, id) do
      nil -> not_found("no credential request #{id}", s)
      request -> ok(%{"request" => request}, s)
    end
  end

  defp do_handle("cancelCredentialRequest", %{path: %{"id" => id}, body: body}, s) do
    case find_request(s, id) do
      %{"status" => "open"} = request ->
        request = %{request | "status" => "cancelled", "close_reason" => body["reason"]}
        ok(%{"request" => request}, put_in(s.credential_requests[request["id"]], request))

      _ ->
        not_found("no open credential request #{id}", s)
    end
  end

  # --- WebPortal ------------------------------------------------------------------------

  defp do_handle("inviteWebPortalUser", %{body: body}, s) do
    invite(s, "invite", body, fn s ->
      if Enum.any?(Map.values(s.web_portal_users), &(&1["email"] == body["email"])),
        do: {:error, error(409, "already_member", "#{body["email"]} has an account", s)},
        else: :ok
    end)
  end

  defp do_handle("createWebPortalSignupLink", %{body: body}, s),
    do: invite(s, "signup_link", body, fn _ -> :ok end)

  defp do_handle("listWebPortalInvites", _req, s),
    do: ok(%{"invites" => sorted(s.invites, "expires_at")}, s)

  defp do_handle("revokeWebPortalInvite", %{path: %{"id" => id}}, s) do
    if Map.has_key?(s.invites, id),
      do: ok(%{}, %{s | invites: Map.delete(s.invites, id)}),
      else: not_found("no invite #{id}", s)
  end

  defp do_handle("listWebPortalUsers", _req, s) do
    users = s.web_portal_users |> Map.values() |> Enum.map(&Map.delete(&1, "email"))
    ok(%{"users" => users}, s)
  end

  defp do_handle(op, %{path: %{"sub" => sub}}, s)
       when op in ~w(disableWebPortalUser enableWebPortalUser signOutWebPortalUser resetWebPortalUser2fa deleteWebPortalUser) do
    case s.web_portal_users[sub] do
      nil ->
        not_found("no account #{sub}", s)

      user ->
        users =
          case op do
            "disableWebPortalUser" ->
              Map.put(s.web_portal_users, sub, %{user | "disabled" => true})

            "enableWebPortalUser" ->
              Map.put(s.web_portal_users, sub, %{user | "disabled" => false})

            "resetWebPortalUser2fa" ->
              Map.put(s.web_portal_users, sub, %{user | "two_factor" => false})

            "deleteWebPortalUser" ->
              Map.delete(s.web_portal_users, sub)

            "signOutWebPortalUser" ->
              s.web_portal_users
          end

        ok(%{}, %{s | web_portal_users: users})
    end
  end

  defp do_handle("getWebPortalSource", _req, s), do: ok(web_portal_source(s), s)

  defp do_handle("setWebPortalSource", %{body: body}, s) do
    s = %{s | web_portal_dir: body["dir"]}
    ok(web_portal_source(s), s)
  end

  # --- Services -------------------------------------------------------------------------

  defp do_handle("listServices", _req, s),
    do: ok(%{"services" => s.services |> Map.values() |> Enum.sort_by(& &1["name"])}, s)

  defp do_handle("createService", %{path: %{"name" => name}, body: body}, s) do
    on_demand = body["on_demand"] == true

    service = %{
      "name" => name,
      "argv" => body["argv"],
      "restart" => body["restart"] || "on_failure",
      "env" => body["env"] || %{},
      "cwd" => body["cwd"],
      "needs" => body["needs"] || [],
      "on_demand" => on_demand,
      "running" => not on_demand,
      "stopped" => false,
      "pid" => if(on_demand, do: nil, else: :rand.uniform(30_000) + 100),
      "restarts" => 0,
      "last_exit" => nil,
      "log" => "/var/log/space-env/#{name}.log"
    }

    ok(service, put_in(s.services[name], service))
  end

  defp do_handle("getService", req, s), do: with_service(req, s, &ok(&1, s))

  defp do_handle("deleteService", req, s) do
    with_service(req, s, fn svc ->
      ok(%{}, %{s | services: Map.delete(s.services, svc["name"])})
    end)
  end

  defp do_handle(op, req, s) when op in ~w(startService stopService restartService) do
    with_service(req, s, fn svc ->
      svc =
        case op do
          "stopService" ->
            %{svc | "running" => false, "stopped" => true, "pid" => nil}

          "startService" ->
            %{
              svc
              | "running" => true,
                "stopped" => false,
                "pid" => svc["pid"] || :rand.uniform(30_000) + 100
            }

          "restartService" ->
            %{
              svc
              | "running" => true,
                "stopped" => false,
                "pid" => :rand.uniform(30_000) + 100,
                "restarts" => svc["restarts"] + 1
            }
        end

      ok(svc, put_in(s.services[svc["name"]], svc))
    end)
  end

  defp do_handle("signalService", req, s), do: with_service(req, s, fn _ -> ok(%{}, s) end)

  defp do_handle("getServiceLogs", req, s), do: with_service(req, s, fn _ -> ok("", s) end)

  # --- everything else: `example_only/0`, or not mocked ----------------------------------

  defp do_handle(_op, _req, _s), do: :unhandled

  # --- waiting --------------------------------------------------------------------------

  @doc false
  # Whether a waiter can be answered now: {:ok, status, body, state} or :wait.
  def try_wait(%{kind: :receive} = w, s) do
    s = expire_leases(s)

    case Enum.split_with(s.inbox, &receivable?(&1, w)) do
      {[], _} ->
        :wait

      {[message | _], _} ->
        inbox = List.delete(s.inbox, message)

        {:ok, 200, %{"message" => message},
         %{s | inbox: inbox, leased: lease(s.leased, message, w)}}
    end
  end

  # A positive lease_s holds the message until acked or until then; 0 or none takes it
  # for good. SpaceEnv.Mock is told when a lease is due, to hand it to a waiting receive.
  defp lease(leased, message, %{lease_s: lease_s}) when is_integer(lease_s) and lease_s > 0 do
    Process.send_after(self(), :leases_due, lease_s * 1000)
    until = System.monotonic_time(:millisecond) + lease_s * 1000
    Map.put(leased, message["id"], %{message: message, until: until})
  end

  defp lease(leased, _message, _waiter), do: leased

  @doc false
  # Leased messages whose lease ended back to the front of the inbox.
  def expire_leases(s) do
    now = System.monotonic_time(:millisecond)
    {due, held} = Enum.split_with(s.leased, fn {_, l} -> l.until <= now end)
    back = due |> Enum.sort_by(fn {_, l} -> l.until end) |> Enum.map(fn {_, l} -> l.message end)
    %{s | inbox: back ++ s.inbox, leased: Map.new(held)}
  end

  @doc false
  # The answer to a waiter whose time is up.
  def wait_over(%{kind: :receive}), do: {200, %{"message" => nil}}

  defp receivable?(m, w) do
    (w.types == [] or m["type"] in w.types) and
      (is_nil(w.context) or m["context_id"] == w.context or
         get_in(m, ["payload", "contextId"]) == w.context)
  end

  @doc false
  # Puts a message in the inbox: {message, state}.
  def deliver(message, s) do
    message =
      envelope(%{"from" => "parent", "from_kind" => "vm", "type" => "agent", "qos" => "notify"})
      |> Map.merge(%{"to" => s.vm})
      |> Map.merge(message)

    message =
      case get_in(message, ["payload", "contextId"]) do
        nil -> message
        context -> Map.put_new(message, "context_id", context)
      end

    {message, %{s | inbox: s.inbox ++ [message]}}
  end

  # --- helpers --------------------------------------------------------------------------

  defp ok(body, s), do: {:reply, 200, body, s}
  # The mock's agents all stand under the caller, which is generic.
  defp coordinator_refused(caller, s) do
    invalid(
      "agent #{inspect(caller["name"])} is generic, and a coordinator only stands under a " <>
        "coordinator: make this one generic or a worker",
      s
    )
  end

  defp invalid(message, s), do: error(400, "invalid", message, s)
  defp not_found(message, s), do: error(404, "not_found", message, s)

  defp error(status, code, message, s) do
    {:reply, status, %{"error" => %{"code" => code, "message" => message, "retry" => false}}, s}
  end

  # The spec's example answer of an operation.
  defp tpl(op) do
    case Spec.operation(op) do
      %{response_example: example} -> example
      nil -> raise ArgumentError, "no operation #{op}"
    end
  end

  defp envelope(fields) do
    Map.merge(
      %{"id" => uuid(), "sent_at" => now(), "expires_at" => now(86_400)},
      fields
    )
  end

  defp wakelocks(s) do
    for {name, expires} <- Enum.sort(s.wakelocks), do: %{"name" => name, "expires_at" => expires}
  end

  defp next_at("at", body), do: body["at"]
  defp next_at("in_s", body), do: now(body["in_s"])
  defp next_at("cron", _body), do: now(60)

  defp sorted(map, key), do: map |> Map.values() |> Enum.sort_by(& &1[key])

  # `+` matches one level, a last `#` any number.
  defp topic_match?(filter, topic),
    do: match_levels(String.split(filter, "/"), String.split(topic, "/"))

  defp match_levels(["#"], _), do: true
  defp match_levels([], []), do: true
  defp match_levels(["+" | f], [_ | t]), do: match_levels(f, t)
  defp match_levels([same | f], [same | t]), do: match_levels(f, t)
  defp match_levels(_, _), do: false

  defp selector_match?("!" <> key, meta), do: not Map.has_key?(meta, key)

  defp selector_match?(term, meta) do
    cond do
      String.contains?(term, "!=") ->
        [k, v] = String.split(term, "!=", parts: 2)
        meta[k] != v

      String.contains?(term, "=") ->
        [k, v] = String.split(term, "=", parts: 2)
        meta[k] == v

      true ->
        Map.has_key?(meta, term)
    end
  end

  defp meta_answer(s, vm), do: %{"vm" => vm, "meta" => s.meta[vm]}

  defp with_machine(%{path: %{"name" => name}}, s, fun) do
    case s.machines[name] do
      nil -> not_found("no VM #{name} in this org", s)
      vm -> fun.(vm)
    end
  end

  defp with_bucket(%{path: %{"name" => name}}, s, fun) do
    case s.buckets[name] do
      nil -> not_found("no bucket #{name}", s)
      bucket -> fun.(bucket)
    end
  end

  defp with_service(%{path: %{"name" => name}}, s, fun) do
    case s.services[name] do
      nil -> not_found("no service #{name}", s)
      svc -> fun.(svc)
    end
  end

  defp checkpoint(name, tags) do
    %{
      "checkpoint" => name || "snap-#{System.unique_integer([:positive])}",
      "id" => uuid(),
      "status" => "committed",
      "tags" => tags,
      "created_at" => now()
    }
  end

  # By name, or by a tag exactly one checkpoint has.
  defp find_checkpoint(cps, name) do
    case Enum.find(cps, &(&1["checkpoint"] == name)) do
      nil ->
        case Enum.filter(cps, &(name in &1["tags"])) do
          [cp] -> {:ok, cp}
          [] -> {:error, "no checkpoint #{name}"}
          _ -> {:error, "more than one checkpoint has the tag #{name}"}
        end

      cp ->
        {:ok, cp}
    end
  end

  defp untag(cps, tags), do: Enum.map(cps, &%{&1 | "tags" => &1["tags"] -- tags})

  defp new_credential_request(name, body, s) do
    request =
      Map.merge(tpl("requestCredential")["request"], %{
        "id" => uuid(),
        "name" => name,
        "label" => body["label"] || name,
        "status" => "open",
        "close_reason" => "",
        "one_time" => body["one_time"] == true,
        "replace" => body["replace"] == true,
        "access" => body["access"],
        "secret" => name,
        "placeholder" => "asp_env_#{name}",
        "fields" =>
          Enum.map(body["fields"] || [], fn f ->
            %{
              "name" => f["name"],
              "label" => f["label"] || "",
              "secret" => f["name"],
              "placeholder" => "asp_env_#{f["name"]}"
            }
          end),
        "created_at" => now(),
        "expires_at" => now(7 * 86_400)
      })

    ok(%{"request" => request}, put_in(s.credential_requests[request["id"]], request))
  end

  # The credentials a request asks for: its fields' names, or its own.
  defp request_names(%{"fields" => [_ | _] = fields}), do: Enum.map(fields, & &1["name"])
  defp request_names(%{"name" => name}), do: [name]

  defp find_request(s, id) do
    s.credential_requests[id] ||
      Enum.find(
        Map.values(s.credential_requests),
        &(&1["status"] == "open" and id in request_names(&1))
      )
  end

  # The bucket lease an `X-Upload-Url` names: {:put | :get, lease}, nil for an unknown
  # token, :other for a URL that is not a bucket file's.
  defp bucket_lease(%{headers: headers}, s) do
    case headers["x-upload-url"] do
      @upload_proxy <> "/b/" <> token -> s.bucket_leases[token]
      _ -> :other
    end
  end

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp bucket_objects(s, name, objects) do
    bucket = %{
      s.buckets[name]
      | "objects" => map_size(objects),
        "stored_bytes" => objects |> Map.values() |> Enum.map(& &1["size"]) |> Enum.sum(),
        "version" => s.buckets[name]["version"] + 1
    }

    %{s | objects: Map.put(s.objects, name, objects), buckets: Map.put(s.buckets, name, bucket)}
  end

  defp page(objects, body) do
    limit = body["limit"] || 1000

    matching =
      objects
      |> Map.values()
      |> Enum.filter(&String.starts_with?(&1["path"], body["prefix"] || ""))
      |> Enum.filter(&(is_nil(body["after"]) or &1["path"] > body["after"]))
      |> Enum.sort_by(& &1["path"])

    {page, rest} = Enum.split(matching, limit)

    case {page, rest} do
      {_, []} -> %{"objects" => page}
      {_, _} -> %{"objects" => page, "next" => List.last(page)["path"]}
    end
  end

  defp content_type(path) do
    case Path.extname(path) do
      ".html" -> "text/html; charset=utf-8"
      ".css" -> "text/css; charset=utf-8"
      ".js" -> "text/javascript; charset=utf-8"
      ".json" -> "application/json"
      ".png" -> "image/png"
      ".svg" -> "image/svg+xml"
      ".txt" -> "text/plain; charset=utf-8"
      _ -> "application/octet-stream"
    end
  end

  defp invite(s, kind, body, check) do
    case check.(s) do
      {:error, reply} ->
        reply

      :ok ->
        days = body["days"] || if(kind == "invite", do: 14, else: 1)

        if days in 1..30 do
          id = uuid()
          expires = now(days * 86_400)
          entry = %{"id" => id, "kind" => kind, "expires_at" => expires, "data" => body["data"]}
          link = "https://dev-1.agent-app.eu/_portal/invite?token=mock-#{id}"
          ok(%{"id" => id, "expires_at" => expires, "link" => link}, put_in(s.invites[id], entry))
        else
          invalid("days must be between 1 and 30", s)
        end
    end
  end

  defp web_portal_source(s) do
    Map.merge(
      tpl("getWebPortalSource"),
      if(s.web_portal_dir, do: %{"dir" => s.web_portal_dir}, else: %{})
    )
  end

  defp now(offset_s \\ 0) do
    DateTime.utc_now()
    |> DateTime.add(offset_s)
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  defp uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::62>> = :crypto.strong_rand_bytes(16)

    <<a::32, b::16, 4::4, c::12, 2::2, d::62>>
    |> Base.encode16(case: :lower)
    |> then(fn <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>> ->
      "#{a}-#{b}-#{c}-#{d}-#{e}"
    end)
  end
end
