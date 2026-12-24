defmodule SpaceEnv.API do
  @moduledoc false
  # Generates one module per tag of the spec (SpaceEnv.Messages, ...) with one function per
  # operation, documented from the spec. See SpaceEnv for the calling conventions.

  alias SpaceEnv.Spec

  @doc false
  def define_all(env) do
    for {tag, tag_doc} <- Spec.tags() do
      ops = Enum.filter(Spec.operations(), &(&1.tag == tag))
      module = Module.concat(SpaceEnv, tag)
      Module.create(module, module_body(tag, tag_doc, ops), Macro.Env.location(env))
    end
  end

  defp module_body(tag, tag_doc, ops) do
    moduledoc = """
    #{tag_doc}

    The `#{tag}` operations of the space-env socket API. Calling conventions, errors and
    the client: `SpaceEnv`.

    | Function | Call | Summary |
    |---|---|---|
    #{Enum.map_join(ops, "\n", &"| `#{&1.name}/#{arity(&1)}` | `#{String.upcase(to_string(&1.method))} #{&1.path}` | #{&1.summary} |")}
    """

    functions = Enum.map(ops, &function/1)

    quote do
      @moduledoc unquote(moduledoc)
      @external_resource unquote(Path.join([__DIR__, "..", "..", "priv", "openapi.json"]))
      unquote_splicing(functions)
    end
  end

  defp arity(op), do: length(op.path_params) + 3

  defp function(op) do
    args = Enum.map(op.path_params, &Macro.var(&1 |> Macro.underscore() |> String.to_atom(), nil))
    types = Enum.map(op.path_params, fn _ -> quote(do: String.t()) end)
    bang = :"#{op.name}!"

    quote do
      @doc unquote(doc(op))
      @spec unquote(op.name)(SpaceEnv.t(), unquote_splicing(types), map() | keyword(), keyword()) ::
              {:ok, term()} | {:error, SpaceEnv.Error.t()}
      def unquote(op.name)(client, unquote_splicing(args), params \\ %{}, opts \\ []) do
        SpaceEnv.call(client, unquote(op.id), [unquote_splicing(args)], params, opts)
      end

      @doc "`#{unquote(op.name)}/#{unquote(arity(op))}`, raising `SpaceEnv.Error` when it fails."
      @spec unquote(bang)(SpaceEnv.t(), unquote_splicing(types), map() | keyword(), keyword()) ::
              term()
      def unquote(bang)(client, unquote_splicing(args), params \\ %{}, opts \\ []) do
        SpaceEnv.call!(client, unquote(op.id), [unquote_splicing(args)], params, opts)
      end
    end
  end

  defp doc(op) do
    [
      "#{op.summary}\n\n`#{String.upcase(to_string(op.method))} #{op.path}` (`#{op.id}`)",
      op.command && "Shell equivalent: `#{op.command}`.",
      op.description,
      params_doc(op),
      answer_doc(op)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  defp params_doc(op) do
    lines =
      Enum.map(op.path_params, &"  * `#{Macro.underscore(&1)}` (path) - see the description.") ++
        Enum.map(op.query_params, &"  * `#{&1}` (query)") ++
        Enum.map(op.header_params, &"  * `#{&1}` (header)") ++
        body_lines(op)

    if lines == [], do: nil, else: "## Parameters\n\n" <> Enum.join(lines, "\n")
  end

  defp body_lines(%{body: :raw}), do: ["  * `body` - the raw bytes to send."]

  defp body_lines(%{body: :json, request_schema: schema}) do
    schema = Spec.resolve(schema) || %{}
    required = schema["required"] || []

    for {name, prop} <- Enum.sort(schema["properties"] || %{}) do
      prop = Spec.resolve(prop) || %{}
      type = prop["type"] |> List.wrap() |> Enum.join(" | ")
      req = if name in required, do: ", required", else: ""
      desc = (prop["description"] || "") |> String.replace("\n", " ") |> String.trim()
      "  * `#{name}` (#{if type == "", do: "any", else: type}#{req}) - #{desc}"
    end
  end

  defp body_lines(_), do: []

  defp answer_doc(%{response_example: nil}), do: nil

  defp answer_doc(%{response_type: :text, response_example: example}),
    do: "## Answer\n\n```text\n#{example}\n```"

  defp answer_doc(%{response_example: example}),
    do: "## Answer\n\n```json\n#{Jason.encode!(example, pretty: true)}\n```"
end

SpaceEnv.API.define_all(__ENV__)
