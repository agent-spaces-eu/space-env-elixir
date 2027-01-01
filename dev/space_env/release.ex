defmodule SpaceEnv.Release do
  @moduledoc """
  Picks the version of the next release from what changed since the last one: the API's
  shape (from the spec), its descriptions, and the library's own files.

  Whether a change is incompatible is the space-env API's breaking-change check's to say
  (`scripts/ci/space-env-spec-check.sh breaks` in the AgentSpaces repository, the rule of
  CI's `space-env:spec-breaking`), run on the previous release's spec and this one
  (`breaks/2`). Whether a compatible one changed the API's shape at all comes from the
  spec reduced to facts: the operations, their parameters, and the properties of their
  request and response bodies, each with its type and whether it is required.
  """

  @typedoc "A release: its version, spec and a digest of the package's other files."
  @type release :: %{version: String.t() | nil, spec: map(), files: String.t()}

  @first "0.1.0"

  # sdk/elixir/dev/space_env/ in the AgentSpaces repository.
  @check Path.expand("../../../../scripts/ci/space-env-spec-check.sh", __DIR__)

  # VERSION is a release's outcome, not a cause: every other file the package ships counts.
  @outcome ["VERSION"]

  @doc "A release read from a directory (a checkout, or an unpacked package)."
  @spec read_dir(Path.t()) :: release()
  def read_dir(dir) do
    version =
      case File.read(Path.join(dir, "VERSION")) do
        {:ok, v} -> String.trim(v)
        _ -> nil
      end

    %{
      version: version,
      spec: dir |> Path.join("priv/openapi.json") |> File.read!() |> Jason.decode!(),
      files: digest(dir)
    }
  end

  # The digest of the files `mix hex.publish` puts in the package (mix.exs `package: files`,
  # each a file or a directory taken whole), as they are in `dir`.
  defp digest(dir) do
    (Mix.Project.config()[:package][:files] -- @outcome)
    |> Enum.flat_map(fn entry ->
      path = Path.join(dir, entry)
      if File.dir?(path), do: Path.wildcard(Path.join(path, "**"), match_dot: true), else: [path]
    end)
    |> Enum.filter(&File.regular?/1)
    # Sorted by the relative path: "." gives ./mix.exs beside lib/..., another dir does not.
    |> Enum.map(&{Path.relative_to(&1, dir), File.read!(&1)})
    |> Enum.sort()
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc """
  The next version and why, or nil when nothing changed. `previous` nil: the first release.
  `breaks` are the breaking changes from `previous`'s spec to `current`'s (`breaks/2`).
  """
  @spec next(release() | nil, release(), [String.t()]) :: {String.t(), String.t()} | nil
  def next(previous, current, breaks \\ [])
  def next(nil, _current, _breaks), do: {@first, "First release."}

  def next(previous, current, breaks) do
    case bump(previous, current, breaks) do
      nil -> nil
      {level, reason} -> {increment(previous.version, level), reason}
    end
  end

  @doc """
  The kind of change from `previous` to `current`, given the breaking changes between
  their specs: `{:breaking | :additive | :patch, reason}`, or nil.
  """
  @spec bump(release(), release(), [String.t()]) ::
          {:breaking | :additive | :patch, String.t()} | nil
  def bump(previous, current, breaks) do
    old = facts(previous.spec)
    new = facts(current.spec)

    cond do
      breaks != [] ->
        {:breaking, "Incompatible API change: " <> Enum.join(Enum.take(breaks, 10), "; ")}

      old != new ->
        {:additive, "API change: #{map_size(Map.drop(new, Map.keys(old)))} new facts."}

      previous.spec != current.spec ->
        {:patch, "The API's descriptions changed."}

      previous.files != current.files ->
        {:patch, "The library changed."}

      true ->
        nil
    end
  end

  defp increment(version, level) do
    %Version{major: major, minor: minor, patch: patch} = Version.parse!(version)

    case {level, major} do
      {:breaking, 0} -> "0.#{minor + 1}.0"
      {:breaking, _} -> "#{major + 1}.0.0"
      {:additive, 0} -> "0.#{minor}.#{patch + 1}"
      {:additive, _} -> "#{major}.#{minor + 1}.0"
      {:patch, _} -> "#{major}.#{minor}.#{patch + 1}"
    end
  end

  @doc false
  # The spec as facts: %{{kind, operation, path} => %{type, enum, required}}. A request's
  # path starts at its body ([]), a response's at its status ("200", "201").
  def facts(spec) do
    for {path, item} <- spec["paths"] || %{},
        {method, op} <- item,
        method in ~w(get post put patch delete),
        key = "#{String.upcase(method)} #{path}",
        fact <- op_facts(spec, key, op),
        into: %{},
        do: fact
  end

  defp op_facts(spec, key, op) do
    params =
      for p <- op["parameters"] || [] do
        p = resolve(spec, p)
        {{:param, key, "#{p["in"]}:#{p["name"]}"}, fact(spec, p["schema"], p["required"] == true)}
      end

    request =
      case resolve(spec, op["requestBody"]) do
        nil -> []
        body -> content_facts(spec, :request, key, [], body["content"], body["required"] == true)
      end

    responses =
      for {status, response} <- op["responses"] || %{},
          String.starts_with?(status, "2"),
          response = resolve(spec, response),
          fact <- content_facts(spec, :response, key, [status], response["content"], true),
          do: fact

    [{{:op, key, []}, %{type: nil, enum: nil, required: false}} | params ++ request ++ responses]
  end

  defp content_facts(spec, kind, key, path, content, required) do
    case content do
      %{"application/json" => %{"schema" => s}} ->
        [{{kind, key, path}, fact(spec, s, required)} | walk(spec, kind, key, s, path, [])]

      nil ->
        [{{kind, key, path}, %{type: [], enum: nil, required: required}}]

      content ->
        [
          {{kind, key, path},
           %{type: Enum.sort(Map.keys(content)), enum: nil, required: required}}
        ]
    end
  end

  # The facts of what a schema holds: its properties, items and map values, through every
  # alternative it allows (a field in some alternatives only is optional).
  defp walk(spec, kind, key, schema, path, seen) do
    for {variant, seen} <- variants(spec, schema, seen),
        required = variant["required"] || [],
        {name, sub, req?} <- children(variant, required),
        child = path ++ [name],
        fact <- [
          {{kind, key, child}, fact(spec, sub, seen, req?)}
          | walk(spec, kind, key, sub, child, seen)
        ] do
      fact
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {k, facts} -> {k, Enum.reduce(facts, &union/2)} end)
  end

  defp children(variant, required) do
    props = for {name, prop} <- variant["properties"] || %{}, do: {name, prop, name in required}
    items = if is_map(variant["items"]), do: [{"[]", variant["items"], true}], else: []

    values =
      if is_map(variant["additionalProperties"]),
        do: [{"{}", variant["additionalProperties"], false}],
        else: []

    props ++ items ++ values
  end

  defp fact(spec, schema, seen \\ [], required) do
    variants = for {v, _} <- variants(spec, schema, seen), do: v

    variants
    |> Enum.map(
      &%{type: &1["type"] |> List.wrap() |> Enum.sort(), enum: &1["enum"], required: required}
    )
    |> Enum.reduce(&union/2)
  end

  # Two alternatives' facts as one: either's types and values, required only in both.
  defp union(a, b) do
    %{
      type:
        if(a.type == [] or b.type == [], do: [], else: Enum.sort(Enum.uniq(a.type ++ b.type))),
      enum: if(a.enum && b.enum, do: Enum.sort(Enum.uniq(a.enum ++ b.enum))),
      required: a.required and b.required
    }
  end

  # A schema as the plain alternatives it allows, each with the refs it went through:
  # $refs resolved (a ref back into itself only by its type, so recursion ends), allOf
  # merged, oneOf and anyOf split.
  defp variants(spec, schema, seen) do
    case schema || %{} do
      %{"$ref" => ref} = schema ->
        resolved = resolve(spec, schema) || %{}

        if ref in seen,
          do: [{Map.take(resolved, ["type", "enum"]), seen}],
          else: variants(spec, resolved, [ref | seen])

      %{"allOf" => parts} = schema ->
        Enum.reduce(parts, variants(spec, Map.delete(schema, "allOf"), seen), fn part, acc ->
          for {a, s1} <- acc,
              {b, s2} <- variants(spec, part, seen),
              do: {merge(a, b), Enum.uniq(s1 ++ s2)}
        end)

      %{} = schema when is_map_key(schema, "oneOf") or is_map_key(schema, "anyOf") ->
        alternatives = (schema["oneOf"] || []) ++ (schema["anyOf"] || [])

        for {base, s1} <- variants(spec, Map.drop(schema, ["oneOf", "anyOf"]), seen),
            alternative <- alternatives,
            {a, s2} <- variants(spec, alternative, seen),
            do: {merge(base, a), Enum.uniq(s1 ++ s2)}

      schema ->
        [{schema, seen}]
    end
  end

  defp merge(a, b) do
    Map.merge(a, b, fn
      "properties", x, y -> Map.merge(x, y)
      "required", x, y -> Enum.uniq(x ++ y)
      "type", x, y -> with([] <- List.wrap(x) -- (List.wrap(x) -- List.wrap(y)), do: y)
      _, _, y -> y
    end)
  end

  defp resolve(spec, %{"$ref" => "#/" <> ref}),
    do: resolve(spec, get_in(spec, String.split(ref, "/")))

  defp resolve(_spec, schema), do: schema

  @doc """
  The breaking changes from spec `old` to spec `new`, one line each, as the space-env API's
  breaking-change check reports them: `scripts/ci/space-env-spec-check.sh breaks` of the
  AgentSpaces repository this library lives in, or the script `SPACE_ENV_SPEC_CHECK` (or
  the option `check:`) names. Equal specs have none, without running it.
  """
  @spec breaks(map(), map(), keyword()) :: [String.t()]
  def breaks(old, new, opts \\ [])
  def breaks(same, same, _opts), do: []

  def breaks(old, new, opts) do
    check = opts[:check] || System.get_env("SPACE_ENV_SPEC_CHECK") || @check

    unless File.regular?(check),
      do: Mix.raise("No breaking-change check at #{check}: set SPACE_ENV_SPEC_CHECK.")

    dir = Path.join(System.tmp_dir!(), "space_env-breaks-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      File.write!(Path.join(dir, "old.json"), Jason.encode!(old))
      File.write!(Path.join(dir, "new.json"), Jason.encode!(new))

      case System.cmd(check, ["breaks", Path.join(dir, "old.json"), Path.join(dir, "new.json")]) do
        {out, 0} -> String.split(out, "\n", trim: true)
        {out, status} -> Mix.raise("The breaking-change check failed (#{status}): #{out}")
      end
    after
      File.rm_rf!(dir)
    end
  end

  @doc """
  The latest stable release of `package` on hex.pm, unpacked to a temporary directory and
  read, or nil when there is none.
  """
  @spec latest_from_hex(String.t()) :: release() | nil
  def latest_from_hex(package) do
    {:ok, _} = Application.ensure_all_started(:req)

    case get("https://hex.pm/api/packages/#{package}") do
      {:ok, 200, body} ->
        info = Jason.decode!(body)
        version = info["latest_stable_version"] || info["latest_version"]
        {:ok, 200, tar} = get("https://repo.hex.pm/tarballs/#{package}-#{version}.tar")

        dir =
          Path.join(
            System.tmp_dir!(),
            "#{package}-#{version}-#{System.unique_integer([:positive])}"
          )

        {:ok, outer} = :erl_tar.extract({:binary, tar}, [:memory])
        contents = outer |> List.keyfind(~c"contents.tar.gz", 0) |> elem(1)
        :ok = :erl_tar.extract({:binary, contents}, [:compressed, cwd: String.to_charlist(dir)])
        %{read_dir(dir) | version: version}

      {:ok, 404, _} ->
        nil

      other ->
        Mix.raise("hex.pm: #{inspect(other)}")
    end
  end

  @doc """
  Whether hex.pm has `version` of `package`. A publish it holds for approval (staged) it
  does not show: the mirror's tag stands for that one.
  """
  @spec on_hex?(String.t(), String.t(), keyword()) :: boolean()
  def on_hex?(package, version, req_options \\ []) do
    {:ok, _} = Application.ensure_all_started(:req)

    case get("https://hex.pm/api/packages/#{package}/releases/#{version}", req_options) do
      {:ok, 200, _} -> true
      {:ok, 404, _} -> false
      other -> Mix.raise("hex.pm: #{inspect(other)}")
    end
  end

  defp get(url, req_options \\ []) do
    case Req.get(url, [decode_body: false, retry: :transient] ++ req_options) do
      {:ok, %Req.Response{status: status, body: body}} -> {:ok, status, body}
      {:error, reason} -> {:error, reason}
    end
  end
end
