defmodule SpaceEnv.Release do
  @moduledoc """
  Picks the version of the next release from what changed since the last one: the API's
  shape (from the spec), its descriptions, and the library's own files.

  The shape is the spec reduced to facts: the operations, their parameters, and the
  properties of their request and response bodies, each with its type and whether it is
  required. A release that loses a fact a client relies on is incompatible.
  """

  @typedoc "A release: its version, spec and a digest of the package's other files."
  @type release :: %{version: String.t() | nil, spec: map(), files: String.t()}

  @first "0.1.0"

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
  """
  @spec next(release() | nil, release()) :: {String.t(), String.t()} | nil
  def next(nil, _current), do: {@first, "First release."}

  def next(previous, current) do
    case bump(previous, current) do
      nil -> nil
      {level, reason} -> {increment(previous.version, level), reason}
    end
  end

  @doc """
  The kind of change from `previous` to `current`: `{:breaking | :additive | :patch,
  reason}`, or nil.
  """
  @spec bump(release(), release()) :: {:breaking | :additive | :patch, String.t()} | nil
  def bump(previous, current) do
    old = facts(previous.spec)
    new = facts(current.spec)

    cond do
      (lost = breaking(old, new)) != [] ->
        {:breaking, "Incompatible API change: " <> Enum.join(Enum.take(lost, 10), "; ")}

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

  # What a client relies on. Whatever it sends (request bodies and parameters) may only
  # get more lenient: nothing gone, no type or enum value less, nothing optional now
  # required, nothing new and required. Whatever it gets (responses) may only get
  # stricter: nothing gone, no type or enum value more, nothing always there now optional.
  defp breaking(old, new) do
    Enum.flat_map(old, fn {key, was} ->
      case Map.fetch(new, key) do
        :error -> ["#{describe(key)} is gone"]
        {:ok, ^was} -> []
        {:ok, now} -> Enum.map(changes(elem(key, 0), was, now), &"#{describe(key)} #{&1}")
      end
    end) ++
      for {key, fact} <- new,
          not Map.has_key?(old, key),
          fact.required,
          elem(key, 0) in [:request, :param],
          parent_known?(key, old),
          do: "#{describe(key)} is new and required"
  end

  defp changes(kind, was, now) when kind in [:request, :param] do
    [
      not within?(was.type, now.type) && "changed type",
      not within?(was.enum, now.enum) && "lost values",
      (now.required and not was.required) && "became required"
    ]
    |> Enum.filter(& &1)
  end

  defp changes(_response, was, now) do
    [
      not within?(now.type, was.type) && "changed type",
      not within?(now.enum, was.enum) && "has new values",
      (was.required and not now.required) && "became optional"
    ]
    |> Enum.filter(& &1)
  end

  # Whether every value `narrow` allows, `wide` allows too; nil and [] allow anything.
  defp within?(_narrow, wide) when wide in [nil, []], do: true
  defp within?(narrow, _wide) when narrow in [nil, []], do: false
  defp within?(narrow, wide), do: narrow -- wide == []

  # A new required field inside a new optional object is not a break; one in an object
  # that was there is.
  defp parent_known?({:request, op, []}, old), do: Map.has_key?(old, {:op, op, []})

  defp parent_known?({:request, op, path}, old),
    do: Map.has_key?(old, {:request, op, Enum.drop(path, -1)})

  defp parent_known?({:param, op, _}, old), do: Map.has_key?(old, {:op, op, []})

  defp describe({:op, op, _}), do: "operation #{op}"
  defp describe({:request, op, []}), do: "#{op} request body"
  defp describe({kind, op, path}), do: "#{op} #{kind} #{Enum.join(List.wrap(path), ".")}"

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
