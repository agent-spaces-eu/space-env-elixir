defmodule SpaceEnv.SpecTest do
  use ExUnit.Case, async: true

  alias SpaceEnv.{Schema, Spec}

  test "every example in the spec is valid against its schema" do
    for op <- Spec.operations() do
      if op.response_type == :json and op.response_example do
        assert Schema.validate(op.response_example, op.response_schema, "#{op.id} answer") == :ok
      end

      request = get_in(Spec.spec(), ["paths", op.path, to_string(op.method), "requestBody"])
      media = get_in(request || %{}, ["content", "application/json"])

      if media && media["example"] do
        assert Schema.validate(media["example"], media["schema"], "#{op.id} request") == :ok
      end
    end
  end

  test "every operation is a documented function of its tag's module" do
    for op <- Spec.operations() do
      arity = length(op.path_params) + 3
      Code.ensure_loaded!(op.module)
      assert function_exported?(op.module, op.name, arity), "#{inspect(op.module)}.#{op.name}"
      assert function_exported?(op.module, :"#{op.name}!", arity)
    end

    {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(SpaceEnv.Messages)

    assert Enum.any?(docs, fn
             {{:function, :send_message, 3}, _, _, %{"en" => doc}, _} ->
               doc =~ "POST /v1/messages"

             _ ->
               false
           end)
  end
end
