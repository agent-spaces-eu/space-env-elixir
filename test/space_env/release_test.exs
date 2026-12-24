defmodule SpaceEnv.ReleaseTest do
  use ExUnit.Case, async: true

  alias SpaceEnv.Release

  @spec_map SpaceEnv.Spec.spec()

  defp release(spec, files \\ "a"), do: %{version: "0.3.1", spec: spec, files: files}

  defp change(path, fun), do: update_in(@spec_map, path, fun)

  test "the first release is 0.1.0" do
    assert {"0.1.0", _} = Release.next(nil, release(@spec_map))
  end

  test "nothing changed: no release" do
    assert Release.next(release(@spec_map), release(@spec_map)) == nil
  end

  test "an operation gone is incompatible: a minor bump below 1.0, a major one above" do
    smaller = change(["paths"], &Map.delete(&1, "/v1/whoami"))
    assert {"0.4.0", "Incompatible" <> _} = Release.next(release(@spec_map), release(smaller))

    assert {"2.0.0", _} =
             Release.next(%{release(@spec_map) | version: "1.4.2"}, release(smaller))
  end

  test "a new optional field is a compatible change, a new required one is not" do
    path = [
      "paths",
      "/v1/messages",
      "post",
      "requestBody",
      "content",
      "application/json",
      "schema"
    ]

    optional = change(path ++ ["properties"], &Map.put(&1, "priority", %{"type" => "integer"}))
    required = update_in(optional, path ++ ["required"], &["priority" | &1])

    assert {"0.3.2", "API change" <> _} = Release.next(release(@spec_map), release(optional))

    assert {"1.5.0", _} =
             Release.next(%{release(@spec_map) | version: "1.4.2"}, release(optional))

    assert {"0.4.0", "Incompatible" <> _} = Release.next(release(@spec_map), release(required))
  end

  test "descriptions or the library's code: a patch" do
    reworded = change(["paths", "/v1/whoami", "get", "description"], &(&1 <> " More."))

    assert {"0.3.2", "The API's descriptions" <> _} =
             Release.next(release(@spec_map), release(reworded))

    assert {"0.3.2", "The library" <> _} =
             Release.next(release(@spec_map), release(@spec_map, "b"))
  end

  describe "compatibility" do
    @json ["content", "application/json", "schema"]

    defp incompatible?(changed),
      do: match?({:breaking, _}, Release.bump(release(@spec_map), release(changed)))

    defp kind(changed) do
      case Release.bump(release(@spec_map), release(changed)) do
        {kind, _} -> kind
        nil -> nil
      end
    end

    test "a field gone from a response made of allOf is incompatible" do
      path = ["paths", "/v1/topics", "post", "responses", "200"] ++ @json ++ ["allOf"]
      smaller = change(path, fn [ref, own] -> [ref, %{own | "properties" => %{}}] end)
      assert incompatible?(smaller)
    end

    test "a field gone from a nullable (oneOf) object in a response is incompatible" do
      path =
        ["paths", "/v1/forges/{forge}", "get", "responses", "200"] ++
          @json ++ ["properties", "connection", "oneOf"]

      smaller =
        change(path, fn [null, object] ->
          [null, update_in(object, ["properties"], &Map.delete(&1, "account"))]
        end)

      assert incompatible?(smaller)
    end

    test "a success response other than 200 gone is incompatible" do
      smaller = change(["paths", "/v1/upload", "post", "responses"], &Map.delete(&1, "201"))
      assert incompatible?(smaller)
    end

    test "a request enum losing a value is incompatible, gaining one is not" do
      path =
        ["paths", "/v1/events", "post", "requestBody"] ++
          @json ++ ["properties", "level", "enum"]

      assert incompatible?(change(path, &List.delete(&1, "warning")))
      assert kind(change(path, &(&1 ++ ["debug"]))) == :additive
    end

    test "a response enum gaining a value is incompatible" do
      path = ["paths", "/v1/agents", "post", "responses", "200"] ++ @json ++ ["allOf"]

      wider =
        change(path, fn [ref, own] ->
          [ref, update_in(own, ["properties", "task", "enum"], &(&1 ++ ["queued"]))]
        end)

      assert incompatible?(wider)
    end

    test "a response field no longer required is incompatible, newly required is not" do
      schema = ["components", "schemas", "Topic"]
      %{"required" => [first | _] = required} = get_in(@spec_map, schema)
      optional = change(schema ++ ["required"], fn _ -> List.delete(required, first) end)
      assert incompatible?(optional)

      assert kind(@spec_map) == nil
      assert Release.bump(release(optional), release(@spec_map)) |> elem(0) == :additive
    end

    test "a request body that becomes required is incompatible" do
      path = ["paths", "/v1/checkpoints", "post", "requestBody"]
      assert incompatible?(change(path, &Map.put(&1, "required", true)))
    end

    test "a map's value type changed in a request is incompatible" do
      path =
        ["paths", "/v1/services/{name}", "put", "requestBody"] ++
          @json ++ ["properties", "env", "additionalProperties"]

      assert incompatible?(change(path, fn _ -> %{"type" => "integer"} end))
    end

    test "a request field that also takes null is compatible, a response one is not" do
      request =
        ["paths", "/v1/events", "post", "requestBody"] ++
          @json ++ ["properties", "kind", "type"]

      assert kind(change(request, fn _ -> ["null", "string"] end)) == :additive

      response = ["components", "schemas", "Topic", "properties", "owner", "type"]
      assert incompatible?(change(response, fn _ -> ["null", "string"] end))
    end
  end

  describe "on_hex?/3" do
    test "a release hex.pm has, one it has not, and an error" do
      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/api/packages/space_env/releases/0.1.1" -> Plug.Conn.send_resp(conn, 200, "{}")
          "/api/packages/space_env/releases/0.1.2" -> Plug.Conn.send_resp(conn, 404, "{}")
          _ -> Plug.Conn.send_resp(conn, 403, "{}")
        end
      end)

      opts = [plug: {Req.Test, __MODULE__}, retry: false]
      assert Release.on_hex?("space_env", "0.1.1", opts)
      refute Release.on_hex?("space_env", "0.1.2", opts)
      assert_raise Mix.Error, ~r/hex.pm/, fn -> Release.on_hex?("space_env", "9.9.9", opts) end
    end
  end

  describe "read_dir/1" do
    @tag :tmp_dir
    test "every file the package ships counts, VERSION does not", %{tmp_dir: dir} do
      for entry <- Mix.Project.config()[:package][:files],
          File.exists?(entry),
          do: File.cp_r!(entry, Path.join(dir, entry))

      before = Release.read_dir(dir)
      assert before.files == Release.read_dir(".").files, "a copy reads unlike the checkout"

      File.write!(Path.join(dir, "VERSION"), "9.9.9")
      assert Release.read_dir(dir).files == before.files

      for file <- ["priv/schema.sql", "lib/space_env/template.eex", "lib/space_env/x.exs"] do
        File.write!(Path.join(dir, file), "new")
        assert Release.read_dir(dir).files != before.files, "#{file} does not count"
        File.rm!(Path.join(dir, file))
      end
    end
  end

  describe "mix space_env.release" do
    @describetag :tmp_dir

    defp copy_package(dir, version) do
      File.mkdir_p!(dir)

      for entry <- Mix.Project.config()[:package][:files],
          File.exists?(entry),
          do: File.cp_r!(entry, Path.join(dir, entry))

      File.write!(Path.join(dir, "VERSION"), version)
      dir
    end

    defp run_task(args) do
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        send(
          self(),
          {:stdout, ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.SpaceEnv.Release.run(args) end)}
        )
      end)

      receive do: ({:stdout, out} -> out)
    end

    test "--output: the version on the first line, the reason on the second", %{tmp_dir: dir} do
      previous = copy_package(Path.join(dir, "prev"), "0.3.1")
      File.write!(Path.join(previous, "README.md"), "Older.\n", [:append])
      out = Path.join(dir, "next")

      assert run_task(["--against", previous, "--output", out]) == "0.3.2\n"
      assert File.read!(out) == "0.3.2\nThe library changed.\n"
    end

    test "--output: nothing to release is an empty first line", %{tmp_dir: dir} do
      previous = copy_package(Path.join(dir, "prev"), "0.3.1")
      out = Path.join(dir, "next")

      assert run_task(["--against", previous, "--output", out]) == ""
      assert File.read!(out) == "\nNothing changed since 0.3.1.\n"
    end

    test "--mirror: a release tagged on GitHub but not yet on hex.pm counts", %{tmp_dir: dir} do
      # hex.pm stages a publish for approval: the mirror is tagged, hex.pm still shows the
      # release before, and the next run must not hand out the tagged version again.
      hex = copy_package(Path.join(dir, "hex"), "0.1.0")
      File.write!(Path.join(hex, "README.md"), "Older.\n", [:append])
      mirror = copy_package(Path.join(dir, "mirror"), "0.1.1")
      File.write!(Path.join(mirror, "README.md"), "Old.\n", [:append])
      out = Path.join(dir, "next")

      assert run_task(["--against", hex, "--mirror", mirror, "--output", out]) == "0.1.2\n"
      assert File.read!(out) == "0.1.2\nThe library changed.\n"
    end

    test "--mirror: the tagged release with this content is nothing new", %{tmp_dir: dir} do
      hex = copy_package(Path.join(dir, "hex"), "0.1.0")
      File.write!(Path.join(hex, "README.md"), "Older.\n", [:append])
      mirror = copy_package(Path.join(dir, "mirror"), "0.1.1")

      assert run_task(["--against", hex, "--mirror", mirror, "--output", Path.join(dir, "n")]) ==
               ""
    end

    test "--mirror: an older tag than hex.pm's latest does not count", %{tmp_dir: dir} do
      hex = copy_package(Path.join(dir, "hex"), "0.2.0")
      File.write!(Path.join(hex, "README.md"), "Older.\n", [:append])
      mirror = copy_package(Path.join(dir, "mirror"), "0.1.1")

      assert run_task(["--against", hex, "--mirror", mirror, "--output", Path.join(dir, "n")]) ==
               "0.2.1\n"
    end

    test "a previous release without a version stops it", %{tmp_dir: dir} do
      previous = copy_package(Path.join(dir, "prev"), "0.3.1")
      File.write!(Path.join(previous, "README.md"), "Older.\n", [:append])
      File.rm!(Path.join(previous, "VERSION"))

      assert_raise Mix.Error, ~r/no version/, fn ->
        run_task(["--against", previous, "--output", Path.join(dir, "next")])
      end
    end
  end
end
