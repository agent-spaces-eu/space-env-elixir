defmodule SpaceEnv.Mock do
  @moduledoc """
  An in-memory mock of the space-env socket API, for development and tests outside a
  machine.

  Every operation of the spec answers in the shape the spec gives. The common ones keep
  state (`SpaceEnv.Mock.Handlers` lists them): messages (with leases and long polls),
  schedules, topics and subscriptions, wakelocks, metadata, machines, forks and checkpoints,
  agents, buckets and their files, credentials and credential requests, services, and the web
  portal's invites and accounts. The rest, `SpaceEnv.Mock.Handlers.example_only/0`, answer
  the spec's example. Requests that break the spec are refused with `400 invalid`, as the
  platform refuses them.

      {:ok, mock} = SpaceEnv.Mock.start_link(vm: "issue-42")
      client = SpaceEnv.new(mock: mock)

  The test side: `deliver/2` puts a message in this machine's inbox, `sent/1` and
  `events/1` show what the code under test sent, `state/1` everything else.

  ## Options

    * `:name` - register the mock under a name.
    * `:vm` - this machine's name (default `"dev-1"`).
    * `:space` - its space (default `"demo"`), `:org` its organization (default `"acme"`).
    * `:grants` - its grants (default: every grant).
    * `:secrets` - the space's credentials: `%{"NAME" => "value"}` (readable in the
      machine), or `%{"NAME" => %{value: "value", guest_readable: false}}`.
    * `:web_portal_users` - accounts of the machine's web portal, as `WebPortalUser` maps.
  """

  use GenServer

  alias SpaceEnv.Mock.Handlers

  @doc "Starts a mock. See the module doc for the options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc false
  def child_spec(opts) do
    %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Puts a message in this machine's inbox, as if someone sent it; a waiting
  `receiveMessage` gets it at once. Fields left out get defaults (`type` `"agent"`, `from`
  `"parent"`, a fresh `id`, ...). Answers the message.
  """
  @spec deliver(GenServer.server(), map()) :: map()
  def deliver(mock, message), do: GenServer.call(mock, {:deliver, stringify(message)})

  @doc "The messages this machine sent (`sendMessage`, `createFork`), oldest first."
  @spec sent(GenServer.server()) :: [map()]
  def sent(mock), do: GenServer.call(mock, :sent)

  @doc "The machine events reported (`reportEvent`), oldest first."
  @spec events(GenServer.server()) :: [map()]
  def events(mock), do: GenServer.call(mock, :events)

  @doc "The mock's whole state, for assertions."
  @spec state(GenServer.server()) :: map()
  def state(mock), do: GenServer.call(mock, :state)

  @doc false
  # One request, routed by SpaceEnv.Mock.Plug: {status, body}.
  def handle(mock, request), do: GenServer.call(mock, {:request, request}, :infinity)

  @doc """
  Serves the mock on a Unix socket, for programs that speak to the socket themselves (or
  the `space-env` command, or `curl --unix-socket`). Needs the optional `:bandit`
  dependency.

      {:ok, _server} = SpaceEnv.Mock.serve(mock, socket: "/tmp/space-env.sock")

  `port: 4999` serves it on TCP (localhost) instead.
  """
  @spec serve(GenServer.server(), keyword()) :: {:ok, pid()} | {:error, term()}
  def serve(mock, opts) do
    unless Code.ensure_loaded?(Bandit) do
      raise "SpaceEnv.Mock.serve/2 needs the :bandit dependency"
    end

    listen =
      case opts[:socket] do
        nil ->
          [ip: :loopback, port: Keyword.fetch!(opts, :port)]

        path ->
          File.rm(path)
          [ip: {:local, path}, port: 0]
      end

    Bandit.start_link([plug: {SpaceEnv.Mock.Plug, mock}, startup_log: false] ++ listen)
  end

  @impl true
  def init(opts), do: {:ok, Handlers.initial_state(opts)}

  @impl true
  def handle_call({:request, request}, from, state) do
    case Handlers.handle(request.op, request, state) do
      {:reply, status, body, state} ->
        {:reply, {status, body}, state}

      {:wait, timeout_ms, waiter, state} ->
        ref = make_ref()
        timer = Process.send_after(self(), {:wait_over, ref}, timeout_ms)
        waiters = state.waiters ++ [%{ref: ref, from: from, timer: timer, spec: waiter}]
        {:noreply, %{state | waiters: waiters}}
    end
  end

  def handle_call({:deliver, message}, _from, state) do
    {message, state} = Handlers.deliver(message, state)
    {:reply, message, wake_waiters(state)}
  end

  def handle_call(:sent, _from, state), do: {:reply, Enum.reverse(state.sent), state}
  def handle_call(:events, _from, state), do: {:reply, Enum.reverse(state.events), state}
  def handle_call(:state, _from, state), do: {:reply, state, state}

  @impl true
  def handle_info({:wait_over, ref}, state) do
    case Enum.split_with(state.waiters, &(&1.ref == ref)) do
      {[waiter], rest} ->
        {status, body} = Handlers.wait_over(waiter.spec)
        GenServer.reply(waiter.from, {status, body})
        {:noreply, %{state | waiters: rest}}

      {[], _} ->
        {:noreply, state}
    end
  end

  # A lease ended: its message is back in the inbox, for a receive that waits.
  def handle_info(:leases_due, state),
    do: {:noreply, state |> Handlers.expire_leases() |> wake_waiters()}

  # After a change, answer each waiter whose wait is now over.
  @doc false
  def wake_waiters(state) do
    Enum.reduce(state.waiters, %{state | waiters: []}, fn waiter, state ->
      case Handlers.try_wait(waiter.spec, state) do
        {:ok, status, body, state} ->
          Process.cancel_timer(waiter.timer)
          GenServer.reply(waiter.from, {status, body})
          state

        :wait ->
          %{state | waiters: state.waiters ++ [waiter]}
      end
    end)
  end

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other
end
