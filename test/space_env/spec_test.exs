defmodule SpaceEnv.SpecTest do
  use ExUnit.Case, async: true

  alias SpaceEnv.{Schema, Spec}
  alias SpaceEnv.Mock.Handlers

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

  test "the mock handles every operation or lists it as answering its example" do
    state = Handlers.initial_state([])
    listed = MapSet.new(Handlers.example_only())
    ids = MapSet.new(Spec.operations(), & &1.id)

    assert MapSet.difference(listed, ids) |> Enum.to_list() == [], "listed, not in the spec"

    for op <- Spec.operations() do
      handled = Handlers.handles?(op.id, request(op), state)

      cond do
        handled and op.id in listed ->
          flunk("#{op.id} is handled; take it off Handlers.example_only/0")

        not handled and op.id not in listed ->
          flunk("#{op.id} is neither handled by the mock nor in Handlers.example_only/0")

        true ->
          :ok
      end
    end
  end

  test "an operation the mock doesn't handle answers not_mocked, not an example" do
    state = Handlers.initial_state([])
    req = %{op: "nope", path: %{}, query: %{}, headers: %{}, body: %{}}

    assert {:reply, 501, %{"error" => %{"code" => "not_mocked"}}, ^state} =
             Handlers.handle("nope", req, state)

    op = Spec.operation("getTools")
    assert {:reply, 200, example, _} = Handlers.handle(op.id, request(op), state)
    assert example == op.response_example
  end

  # The request the mock's plug would build from the operation's examples.
  defp request(op) do
    spec = get_in(Spec.spec(), ["paths", op.path, to_string(op.method)])
    body = get_in(spec, ["requestBody", "content", "application/json", "example"]) || %{}

    %{
      op: op.id,
      path: Map.new(op.path_params, &{to_string(&1), "nothing-here"}),
      query: %{},
      headers: %{},
      body: if(op.body == :json, do: body, else: "")
    }
  end
end
