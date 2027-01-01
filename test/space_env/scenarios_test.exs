defmodule SpaceEnv.ScenariosTest do
  @moduledoc """
  The shared scenarios (`sdk/scenarios/`, its README has the format) on the mock, each on a
  fresh one, through its plug as a client's HTTP reaches it. Outside the AgentSpaces
  repository (the GitHub mirror has this directory only) there are none to run; in its CI
  that fails.
  """
  use ExUnit.Case, async: true

  import Plug.Test

  alias SpaceEnv.{Mock, Spec}

  @dir Path.expand("../../../scenarios", __DIR__)
  @files @dir |> Path.join("*.yaml") |> Path.wildcard() |> Enum.sort()

  for file <- @files, do: @external_resource(file)

  @in_repo File.dir?(@dir) or System.get_env("GITLAB_CI") == "true"

  @tag skip: if(@in_repo, do: false, else: "no sdk/scenarios/ outside the AgentSpaces repository")
  test "the scenarios are there" do
    assert length(@files) >= 4, "no scenarios in #{@dir}"
  end

  for file <- @files do
    @file_path file
    test "scenario #{Path.basename(file, ".yaml")}" do
      run(YamlElixir.read_from_file!(@file_path))
    end
  end

  defp run(%{"steps" => steps}) do
    {:ok, mock} = Mock.start_link(vm: "issue-42", space: "demo", org: "acme")

    steps
    |> Enum.with_index(1)
    |> Enum.reduce(%{}, fn {step, n}, saved -> step(mock, step, n, saved) end)
  end

  defp step(mock, step, n, saved) do
    id = step["call"]
    op = Spec.operation(id) || flunk("step #{n}: no operation #{id}")
    path_values = fill(step["path"] || %{}, saved)
    query = fill(step["query"] || %{}, saved)
    body = if Map.has_key?(step, "body"), do: Jason.encode!(fill(step["body"], saved)), else: ""

    path =
      Regex.replace(~r/\{(\w+)\}/, op.path, fn _, name ->
        URI.encode(to_string(Map.fetch!(path_values, name)))
      end)

    path = if query == %{}, do: path, else: path <> "?" <> URI.encode_query(query)

    conn =
      conn(op.method, path, body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Mock.Plug.call(mock)

    answer = if conn.resp_body == "", do: nil, else: Jason.decode!(conn.resp_body)
    where = "step #{n} (#{id}): #{inspect(answer)}"
    assert conn.status == (step["status"] || 200), where

    if Map.has_key?(step, "answer") do
      assert matches?(fill(step["answer"], saved), answer), where
    end

    Enum.reduce(step["save"] || %{}, saved, fn {name, at}, saved ->
      case dig(answer, String.split(at, ".")) do
        {:ok, value} -> Map.put(saved, name, value)
        :error -> flunk("#{where}: no #{at}")
      end
    end)
  end

  defp matches?(want, got) when is_map(want) and is_map(got),
    do: Enum.all?(want, fn {k, v} -> Map.has_key?(got, k) and matches?(v, got[k]) end)

  defp matches?(want, got) when is_list(want) and is_list(got),
    do:
      length(want) == length(got) and
        Enum.all?(Enum.zip(want, got), fn {w, g} -> matches?(w, g) end)

  defp matches?(want, got), do: want == got

  # {:ok, value} (false and nil too) or :error when the answer has nothing there.
  defp dig(value, []), do: {:ok, value}

  defp dig(map, [k | rest]) when is_map(map) do
    if Map.has_key?(map, k), do: dig(map[k], rest), else: :error
  end

  defp dig(list, [i | rest]) when is_list(list) do
    case Integer.parse(i) do
      {i, ""} when i >= 0 and i < length(list) -> dig(Enum.at(list, i), rest)
      _ -> :error
    end
  end

  defp dig(_, _), do: :error

  defp fill(map, saved) when is_map(map), do: Map.new(map, fn {k, v} -> {k, fill(v, saved)} end)
  defp fill(list, saved) when is_list(list), do: Enum.map(list, &fill(&1, saved))

  defp fill("${" <> rest = s, saved) do
    case String.split(rest, "}", parts: 2) do
      [name, ""] when is_map_key(saved, name) -> saved[name]
      _ -> interpolate(s, saved)
    end
  end

  defp fill(s, saved) when is_binary(s), do: interpolate(s, saved)
  defp fill(other, _saved), do: other

  defp interpolate(s, saved) do
    Regex.replace(~r/\$\{(\w+)\}/, s, fn whole, name ->
      if Map.has_key?(saved, name), do: to_string(saved[name]), else: whole
    end)
  end
end
