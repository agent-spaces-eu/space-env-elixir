defmodule SpaceEnv.Conformance do
  @moduledoc false
  # Checks an answer against the spec: a success against its operation's answer schema, an
  # error against Error.

  import ExUnit.Assertions

  def assert_conforms(op_id, result) do
    op = SpaceEnv.Spec.operation(op_id)

    case result do
      {:ok, body} when op.response_type == :json ->
        assert SpaceEnv.Schema.validate(body, op.response_schema, op_id) == :ok
        body

      {:ok, body} ->
        body

      {:error, %SpaceEnv.Error{body: body}} ->
        assert SpaceEnv.Schema.validate(body, %{"$ref" => "#/components/schemas/Error"}, op_id) ==
                 :ok

        result
    end
  end
end
