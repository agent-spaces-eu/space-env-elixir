defmodule SpaceEnv.Spec.Ref do
  @moduledoc false
  # Resolves `$ref`s; apart from SpaceEnv.Spec, whose body uses it at compile time.

  def resolve(%{"$ref" => "#/" <> ref}, spec),
    do: spec |> get_in(String.split(ref, "/")) |> resolve(spec)

  def resolve(schema, _spec), do: schema
end

defmodule SpaceEnv.Spec do
  @moduledoc """
  The OpenAPI spec this library is built from (`priv/openapi.json`), read at compile time.

  The API modules (`SpaceEnv.Messages`, `SpaceEnv.Machines`, ...) are generated from it, and
  `SpaceEnv.Mock` answers it. `operations/0` lists every operation with what a client needs
  to call it, which also suits an agent that wants to discover the API at run time.
  """

  alias SpaceEnv.Spec.Ref

  @path Path.join([__DIR__, "..", "..", "priv", "openapi.json"])
  @external_resource @path
  @spec_map @path |> File.read!() |> JSON.decode!()

  @methods ~w(get post put patch delete)

  @typedoc "One operation of the API."
  @type operation :: %{
          id: String.t(),
          name: atom(),
          tag: String.t(),
          module: module(),
          method: atom(),
          path: String.t(),
          path_params: [String.t()],
          query_params: [String.t()],
          header_params: [String.t()],
          body: :json | :raw | nil,
          body_required: boolean(),
          request_schema: map() | nil,
          response_type: :json | :text | :raw,
          response_schema: map() | nil,
          response_example: term(),
          summary: String.t(),
          description: String.t(),
          command: String.t() | nil
        }

  @doc "The whole spec, decoded."
  @spec spec() :: map()
  def spec, do: @spec_map

  @doc "The API's version, `info.version` of the spec."
  @spec api_version() :: String.t()
  def api_version, do: @spec_map["info"]["version"]

  @doc "Resolves a `$ref` (`#/components/...`), or returns the schema as it is."
  @spec resolve(map() | nil) :: map() | nil
  def resolve(schema), do: Ref.resolve(schema, @spec_map)

  @operations (for {path, item} <- @spec_map["paths"],
                   {method, op} <- item,
                   method in @methods do
                 params =
                   Enum.map(
                     (item["parameters"] || []) ++ (op["parameters"] || []),
                     &Ref.resolve(&1, @spec_map)
                   )

                 names = fn place ->
                   for %{"in" => ^place, "name" => n} <- params, do: n
                 end

                 {body, body_required, request_schema} =
                   case Ref.resolve(op["requestBody"], @spec_map) do
                     nil ->
                       {nil, false, nil}

                     %{"content" => %{"application/json" => media}} = rb ->
                       {:json, rb["required"] == true, media["schema"]}

                     rb ->
                       {:raw, rb["required"] == true, nil}
                   end

                 # The success answer: 200, else the first 2xx (an upload answers 201).
                 ok =
                   op["responses"]
                   |> Enum.filter(fn {status, _} -> String.starts_with?(status, "2") end)
                   |> Enum.sort()
                   |> List.first({nil, %{}})
                   |> elem(1)
                   |> Ref.resolve(@spec_map)

                 content = ok["content"] || %{}

                 {response_type, media} =
                   cond do
                     m = content["application/json"] -> {:json, m}
                     m = content["text/plain"] -> {:text, m}
                     true -> {:raw, content |> Map.values() |> List.first() || %{}}
                   end

                 tag = hd(op["tags"])

                 %{
                   id: op["operationId"],
                   name: op["operationId"] |> Macro.underscore() |> String.to_atom(),
                   tag: tag,
                   module: Module.concat(SpaceEnv, tag),
                   method: String.to_atom(method),
                   path: path,
                   path_params:
                     Regex.scan(~r/\{([^}]+)\}/, path, capture: :all_but_first)
                     |> List.flatten(),
                   query_params: names.("query"),
                   header_params: names.("header"),
                   body: body,
                   body_required: body_required,
                   request_schema: request_schema,
                   response_type: response_type,
                   response_schema: media["schema"],
                   response_example: media["example"],
                   summary: op["summary"] || "",
                   description: op["description"] || "",
                   command: op["x-space-env-command"]
                 }
               end)
              |> Enum.sort_by(&{&1.tag, &1.path, &1.method})

  @doc "Every operation of the API."
  @spec operations() :: [operation()]
  def operations, do: @operations

  @doc "The operation with this `operationId` (as in the spec, or as the function's atom)."
  @spec operation(String.t() | atom()) :: operation() | nil
  def operation(id) when is_atom(id), do: Enum.find(@operations, &(&1.name == id))
  def operation(id), do: Enum.find(@operations, &(&1.id == id))

  @doc "The tags (one module each), in the spec's order, with their descriptions."
  @spec tags() :: [{String.t(), String.t()}]
  def tags, do: for(t <- @spec_map["tags"], do: {t["name"], t["description"] || ""})
end
