defmodule SpaceEnv do
  @moduledoc """
  A client for the AgentSpaces space-env socket API: the API that programs inside an
  AgentSpaces machine use to reach the platform (messages, schedules, topics, machines,
  checkpoints, buckets, credentials, services and web portals).

  Inside a machine the API is served on the Unix socket `/run/space-env/api.sock`; the
  platform knows which machine a call comes from, so there is no API key.

      client = SpaceEnv.new()
      {:ok, me} = SpaceEnv.Identity.whoami(client)

      {:ok, _} =
        SpaceEnv.Messages.send_message(client, %{
          to: "agent:reviewer",
          type: "agent",
          payload: %{role: "ROLE_USER", parts: [%{text: "Please review MR !42"}]}
        })

  Outside a machine, use the mock backend:

      {:ok, mock} = SpaceEnv.Mock.start_link(vm: "issue-42")
      client = SpaceEnv.new(mock: mock)

  ## Calling conventions

  Every operation of the spec is a function of the module named after its tag
  (`SpaceEnv.Messages.send_message/3`, `SpaceEnv.Machines.get_machine/4`, ...), named after
  its `operationId`. Its arguments are:

    * the client,
    * the path parameters, in the order of the path (`get_machine(client, "issue-42")`),
    * `params`, a map or keyword list: query and header parameters by name, the rest is the
      JSON body. An operation with a raw body (an upload) takes it as `:body`,
    * `opts`, Req options for this call (`receive_timeout: 90_000`, say).

  A call answers `{:ok, body}` (any 2xx) (decoded JSON with string keys, or text for the logs) or
  `{:error, %SpaceEnv.Error{}}`. Each function has a `!` variant that raises the error.

  `call/5` calls any operation by its `operationId`, and `SpaceEnv.Spec.operations/0`
  lists them: handy for an agent that discovers the API at run time.

  The descriptions come from the spec, which is published at
  <https://docs.agent-spaces.eu/space-env/openapi.yaml>; the platform's documentation is at
  <https://docs.agent-spaces.eu>.
  """

  @enforce_keys [:req]
  defstruct [:req]

  @type t :: %__MODULE__{req: Req.Request.t()}

  @default_socket "/run/space-env/api.sock"

  # receive and credential waits hold a call for up to 60 s.
  @receive_timeout 75_000

  @by_id Map.new(SpaceEnv.Spec.operations(), &{&1.id, &1})

  @doc """
  A client.

  ## Options

    * `:socket` - the Unix socket (default `$SPACE_ENV_SOCKET`, else
      `#{@default_socket}`).
    * `:base_url` - talk HTTP to this URL instead of a socket (a mock served on TCP).
    * `:mock` - a `SpaceEnv.Mock` (pid or name): calls go to it in process, no socket.
    * `:plug` - any plug to send the calls to (as `Req`'s `:plug` option).
    * `:req_options` - more `Req` options for every call.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    transport =
      cond do
        mock = opts[:mock] -> [base_url: "http://space-env", plug: {SpaceEnv.Mock.Plug, mock}]
        plug = opts[:plug] -> [base_url: "http://space-env", plug: plug]
        url = opts[:base_url] -> [base_url: url]
        true -> [base_url: "http://space-env", unix_socket: socket(opts)]
      end

    req =
      Req.new(
        transport ++
          [receive_timeout: @receive_timeout, retry: false, redirect: false] ++
          Keyword.get(opts, :req_options, [])
      )

    %__MODULE__{req: req}
  end

  defp socket(opts) do
    opts[:socket] || System.get_env("SPACE_ENV_SOCKET") || @default_socket
  end

  @doc """
  Calls the operation `operation_id` (`"sendMessage"`, or `:send_message`) with its path
  parameters in order, `params` and Req `opts`. See the module doc.
  """
  @spec call(t(), String.t() | atom(), [String.t()], map() | keyword(), keyword()) ::
          {:ok, term()} | {:error, SpaceEnv.Error.t()}
  def call(%__MODULE__{req: req}, operation_id, path_values \\ [], params \\ %{}, opts \\ []) do
    op = fetch_operation!(operation_id)
    params = normalize(params)

    {query, params} = take(params, op.query_params)
    {headers, params} = take(params, op.header_params)

    req_opts =
      [
        method: op.method,
        url: build_path(op, path_values),
        params: query,
        headers: headers,
        decode_body: op.response_type == :json
      ] ++ body(op, params) ++ opts

    case Req.request(req, req_opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, SpaceEnv.Error.from_response(status, decode_error(body))}

      {:error, exception} ->
        {:error, SpaceEnv.Error.unreachable(exception)}
    end
  end

  @doc "`call/5`, raising `SpaceEnv.Error` when the call fails."
  @spec call!(t(), String.t() | atom(), [String.t()], map() | keyword(), keyword()) :: term()
  def call!(client, operation_id, path_values \\ [], params \\ %{}, opts \\ []) do
    case call(client, operation_id, path_values, params, opts) do
      {:ok, body} -> body
      {:error, error} -> raise error
    end
  end

  defp fetch_operation!(id) when is_atom(id) do
    SpaceEnv.Spec.operation(id) || raise ArgumentError, "no operation #{inspect(id)}"
  end

  defp fetch_operation!(id) do
    Map.get(@by_id, id) || raise ArgumentError, "no operation #{inspect(id)}"
  end

  defp build_path(op, values) do
    if length(values) != length(op.path_params) do
      raise ArgumentError,
            "#{op.id} takes the path parameters #{inspect(op.path_params)}, got #{inspect(values)}"
    end

    op.path_params
    |> Enum.zip(values)
    |> Enum.reduce(op.path, fn {name, value}, path ->
      # Slashes stay: a topic's name is the whole topic, slashes and all.
      encoded = URI.encode(to_string(value), &(URI.char_unreserved?(&1) or &1 == ?/))
      String.replace(path, "{#{name}}", encoded)
    end)
  end

  defp normalize(params) do
    Map.new(params, fn {k, v} -> {to_string(k), v} end)
  end

  # Takes the parameters named in `names` (an exact name, or its snake_case form:
  # `X-Upload-Url` as `x_upload_url`).
  defp take(params, names) do
    Enum.reduce(names, {[], params}, fn name, {taken, rest} ->
      key = Enum.find([name, snake(name)], &Map.has_key?(rest, &1))

      case key do
        nil -> {taken, rest}
        key -> {[{name, to_string(Map.fetch!(rest, key))} | taken], Map.delete(rest, key)}
      end
    end)
  end

  defp snake(name), do: name |> String.downcase() |> String.replace("-", "_")

  defp body(%{body: :json}, params) when params == %{}, do: [json: %{}]
  defp body(%{body: :json}, params), do: [json: params]
  defp body(%{body: :raw}, params), do: [body: Map.get(params, "body", "")] ++ leftover(params)
  defp body(op, params), do: leftover(op, params)

  defp leftover(params) do
    case Map.keys(Map.delete(params, "body")) do
      [] -> []
      keys -> raise ArgumentError, "unknown parameters #{inspect(keys)}"
    end
  end

  defp leftover(op, params) do
    case Map.keys(params) do
      [] -> []
      keys -> raise ArgumentError, "#{op.id} takes no parameters #{inspect(keys)}"
    end
  end

  defp decode_error(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      _ -> body
    end
  end

  defp decode_error(body), do: body
end
