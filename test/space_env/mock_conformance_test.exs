defmodule SpaceEnv.MockConformanceTest do
  use ExUnit.Case, async: true

  import SpaceEnv.Conformance

  alias SpaceEnv.Spec

  test "every operation answers the mock in the spec's shape" do
    {:ok, mock} = SpaceEnv.Mock.start_link(vm: "issue-42", secrets: %{"DB_PASSWORD" => "pw"})
    client = SpaceEnv.new(mock: mock)

    answered =
      for op <- Spec.operations() do
        request = get_in(Spec.spec(), ["paths", op.path, to_string(op.method), "requestBody"])
        body = get_in(request || %{}, ["content", "application/json", "example"]) || %{}
        params = Map.merge(if(op.body == :json, do: body, else: %{}), query_examples(op))
        # Don't wait out the long polls' examples.
        params =
          if Map.has_key?(params, "timeout_s"), do: %{params | "timeout_s" => 0}, else: params

        path = Enum.map(op.path_params, fn _ -> "nothing-here" end)

        result = SpaceEnv.call(client, op.id, path, params, receive_timeout: 5_000)
        assert_conforms(op.id, result)
        {op, result}
      end

    # Without a path parameter naming something that isn't there, every call succeeds, but
    # for those whose example names something a new mock doesn't have.
    failed = for {op, {:error, e}} <- answered, op.path_params == [], do: {op.id, e.code}
    assert failed == [{"serveBucket", "not_found"}, {"unsubscribe", "not_found"}]
  end

  defp query_examples(op) do
    params = get_in(Spec.spec(), ["paths", op.path, to_string(op.method), "parameters"]) || []

    for %{"in" => "query", "name" => name} = p <- params,
        example = p["example"] || List.first(get_in(p, ["schema", "examples"]) || []),
        into: %{},
        do: {name, example}
  end

  test "a body that breaks the spec is refused as the platform refuses it" do
    {:ok, mock} = SpaceEnv.Mock.start_link()
    client = SpaceEnv.new(mock: mock)

    assert {:error, %SpaceEnv.Error{status: 400, code: "invalid", retry: false}} =
             SpaceEnv.Messages.send_message(client, %{to: "x", type: "agent", nonsense: 1})

    assert {:error, %SpaceEnv.Error{status: 404, code: "not_found"}} =
             SpaceEnv.Machines.get_machine(client, "nope")
  end
end
