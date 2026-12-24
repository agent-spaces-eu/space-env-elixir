defmodule SpaceEnv.SocketTest do
  use ExUnit.Case, async: true

  # A short path: a Unix socket's may be at most 107 bytes.
  setup do
    dir = Path.join(System.tmp_dir!(), "se-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "the client speaks to a mock served on a Unix socket", %{dir: dir} do
    socket = Path.join(dir, "api.sock")
    {:ok, mock} = SpaceEnv.Mock.start_link(vm: "issue-42")
    {:ok, _} = SpaceEnv.Mock.serve(mock, socket: socket)

    client = SpaceEnv.new(socket: socket)
    assert %{"vm" => "issue-42"} = SpaceEnv.Identity.whoami!(client)
    assert %{"owner" => "issue-42"} = SpaceEnv.Topics.create_topic!(client, %{name: "space/a/b"})
    assert %{"topic" => "space/a/b"} = SpaceEnv.Topics.delete_topic!(client, "space/a/b")

    assert {:error, %SpaceEnv.Error{code: "unreachable", retry: true}} =
             SpaceEnv.Identity.whoami(SpaceEnv.new(socket: Path.join(dir, "none.sock")))
  end
end
