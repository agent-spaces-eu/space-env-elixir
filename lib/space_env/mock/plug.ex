defmodule SpaceEnv.Mock.Plug do
  @moduledoc """
  The HTTP face of a `SpaceEnv.Mock`: routes a request to its operation, checks the body
  against the spec (an invalid one is a 400 `invalid`, as on the platform), and answers
  what the mock says.

  Use it as `Req`'s plug (`SpaceEnv.new(mock: mock)` does), in your own router
  (`forward "/space-env", to: SpaceEnv.Mock.Plug, init_opts: mock`), or served on a socket
  with `SpaceEnv.Mock.serve/2`.
  """

  @behaviour Plug

  import Plug.Conn

  alias SpaceEnv.Spec

  @routes Spec.operations()
          |> Enum.map(fn op ->
            segments = String.split(op.path, "/", trim: true)
            last = length(segments) - 1

            pattern =
              segments
              |> Enum.with_index()
              |> Enum.map_join("/", fn
                {"{" <> _, ^last} -> "(.+)"
                {"{" <> _, _} -> "([^/]+)"
                {lit, _} -> Regex.escape(lit)
              end)

            literals = Enum.count(segments, &(not String.starts_with?(&1, "{")))
            {"^/#{pattern}$", op.id, literals}
          end)
          |> Enum.sort_by(fn {_, _, literals} -> -literals end)

  @methods %{
    "GET" => :get,
    "POST" => :post,
    "PUT" => :put,
    "PATCH" => :patch,
    "DELETE" => :delete
  }

  @impl true
  def init(mock), do: mock

  @impl true
  def call(conn, mock) do
    method = Map.get(@methods, conn.method)

    # The path below the mount (`path_info`), so a router's `forward` reaches it too; its
    # segments are still percent-encoded, so a topic name's `%2F` stays in its segment.
    case route("/" <> Enum.join(conn.path_info, "/"), method) do
      {:ok, op, path_params} -> handle(conn, mock, op, path_params)
      :method_not_allowed -> send_resp(conn, 405, "")
      :not_found -> send_resp(conn, 404, "")
    end
  end

  defp route(path, method) do
    matches =
      for {pattern, id, _} <- @routes,
          m = Regex.run(Regex.compile!(pattern), path, capture: :all_but_first),
          do: {Map.fetch!(by_id(), id), m}

    case Enum.find(matches, fn {op, _} -> op.method == method end) do
      {op, values} -> {:ok, op, Enum.zip(op.path_params, Enum.map(values, &URI.decode/1))}
      nil when matches != [] -> :method_not_allowed
      nil -> :not_found
    end
  end

  defp by_id, do: Map.new(Spec.operations(), &{&1.id, &1})

  defp handle(conn, mock, op, path_params) do
    conn = fetch_query_params(conn)
    {:ok, raw, conn} = read_body(conn, length: 64 * 1024 * 1024)

    with {:ok, body} <- decode(op, raw),
         :ok <- check(op, body) do
      request = %{
        op: op.id,
        path: Map.new(path_params),
        query: conn.query_params,
        headers: Map.new(conn.req_headers),
        body: body
      }

      {status, answer} = SpaceEnv.Mock.handle(mock, request)
      respond(conn, op, status, answer)
    else
      {:error, message} ->
        respond(conn, op, 400, error("invalid", message))
    end
  end

  defp decode(%{body: :json}, ""), do: {:ok, %{}}

  defp decode(%{body: :json}, raw) do
    case Jason.decode(raw) do
      {:ok, body} -> {:ok, body}
      {:error, _} -> {:error, "the body is not JSON"}
    end
  end

  defp decode(_op, raw), do: {:ok, raw}

  defp check(%{body: :json, request_schema: schema}, body) do
    case SpaceEnv.Schema.validate(body, schema) do
      :ok -> :ok
      {:error, problems} -> {:error, Enum.join(problems, "; ")}
    end
  end

  defp check(_op, _body), do: :ok

  defp respond(conn, %{response_type: :text}, 200, answer) when is_binary(answer) do
    conn |> put_resp_content_type("text/plain") |> send_resp(200, answer)
  end

  # A file's bytes, with the type it was stored with (a bucket download).
  defp respond(conn, %{response_type: :raw}, 200, {:file, content_type, bytes}) do
    conn |> put_resp_header("content-type", content_type) |> send_resp(200, bytes)
  end

  defp respond(conn, %{response_type: :raw}, 200, answer) when is_binary(answer) do
    conn |> put_resp_content_type("application/octet-stream") |> send_resp(200, answer)
  end

  defp respond(conn, _op, status, answer) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(answer))
  end

  defp error(code, message),
    do: %{"error" => %{"code" => code, "message" => message, "retry" => false}}
end
