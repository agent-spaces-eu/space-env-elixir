defmodule SpaceEnv.Mock.PlugTest do
  use ExUnit.Case, async: true

  import Plug.Test

  alias SpaceEnv.{Mock, Topics}

  setup do
    {:ok, mock} = Mock.start_link(vm: "issue-42")
    %{mock: mock}
  end

  # What a router's `forward "/space-env", to: SpaceEnv.Mock.Plug` does: the mount comes off
  # path_info, request_path keeps it.
  defp forwarded(conn, mock) do
    "/space-env/" <> below = conn.request_path
    Plug.forward(conn, String.split(below, "/"), SpaceEnv.Mock.Plug, mock)
  end

  test "routes a request on its own path", %{mock: mock} do
    conn = conn(:get, "/v1/whoami") |> SpaceEnv.Mock.Plug.call(mock)
    assert conn.status == 200
    assert %{"vm" => "issue-42"} = Jason.decode!(conn.resp_body)
  end

  # CodeRabbit on 481d253f7: a forward strips the mount from path_info only.
  test "routes a request forwarded from a router's mount", %{mock: mock} do
    conn = conn(:get, "/space-env/v1/whoami") |> forwarded(mock)
    assert conn.status == 200
    assert %{"vm" => "issue-42"} = Jason.decode!(conn.resp_body)
  end

  test "a topic name with slashes, encoded or not, comes through the mount", %{mock: mock} do
    Topics.create_topic!(SpaceEnv.new(mock: mock), %{name: "space/build/done"})

    conn = conn(:delete, "/space-env/v1/topics/space%2Fbuild/done") |> forwarded(mock)
    assert conn.status == 200
    assert %{"topic" => "space/build/done"} = Jason.decode!(conn.resp_body)
  end
end
