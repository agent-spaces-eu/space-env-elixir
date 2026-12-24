defmodule SpaceEnv.Schema do
  @moduledoc """
  Checks a JSON value against a schema of the spec: the subset of JSON Schema it uses
  (`type`, `properties`, `required`, `additionalProperties`, `items`, `enum`, `const`,
  `oneOf`, `anyOf`, `allOf`, `minimum`, `maximum`, `minLength`, `maxLength`, `maxItems`,
  `$ref`).

  `SpaceEnv.Mock` refuses requests that fail their schema, as the platform does, and the
  tests check every answer of the mock against its schema.
  """

  @doc """
  `:ok`, or `{:error, problems}` with one line per problem (`body.files[0].size: expected
  integer`).
  """
  @spec validate(term(), map() | nil, String.t()) :: :ok | {:error, [String.t()]}
  def validate(value, schema, at \\ "body") do
    case check(value, SpaceEnv.Spec.resolve(schema), at) do
      [] -> :ok
      problems -> {:error, problems}
    end
  end

  defp check(_value, nil, _at), do: []
  defp check(_value, schema, _at) when schema == %{}, do: []

  defp check(value, %{"$ref" => _} = schema, at),
    do: check(value, SpaceEnv.Spec.resolve(schema), at)

  defp check(value, schema, at) do
    case type_problems(value, schema["type"], at) do
      [] ->
        Enum.flat_map(
          [&enum/3, &combinators/3, &object/3, &array/3, &bounds/3],
          & &1.(value, schema, at)
        )

      problems ->
        problems
    end
  end

  defp type_problems(_value, nil, _at), do: []

  defp type_problems(value, types, at) do
    types = List.wrap(types)

    if Enum.any?(types, &type?(value, &1)),
      do: [],
      else: ["#{at}: expected #{Enum.join(types, " or ")}, got #{inspect(value, limit: 5)}"]
  end

  defp type?(v, "string"), do: is_binary(v)
  defp type?(v, "integer"), do: is_integer(v)
  defp type?(v, "number"), do: is_number(v)
  defp type?(v, "boolean"), do: is_boolean(v)
  defp type?(v, "object"), do: is_map(v)
  defp type?(v, "array"), do: is_list(v)
  defp type?(v, "null"), do: is_nil(v)
  defp type?(_v, _), do: true

  defp enum(value, %{"enum" => values}, at) do
    if value in values,
      do: [],
      else: ["#{at}: #{inspect(value)} is not one of #{inspect(values)}"]
  end

  defp enum(value, %{"const" => c}, at) do
    if value == c, do: [], else: ["#{at}: expected #{inspect(c)}"]
  end

  defp enum(_, _, _), do: []

  defp combinators(value, schema, at) do
    any = fn list -> Enum.any?(list, &(check(value, SpaceEnv.Spec.resolve(&1), at) == [])) end

    Enum.flat_map(
      [
        {"oneOf", any, "matches none of oneOf"},
        {"anyOf", any, "matches none of anyOf"}
      ],
      fn {key, ok?, msg} ->
        case schema[key] do
          nil -> []
          list -> if ok?.(list), do: [], else: ["#{at}: #{msg}"]
        end
      end
    ) ++ Enum.flat_map(schema["allOf"] || [], &check(value, SpaceEnv.Spec.resolve(&1), at))
  end

  defp object(value, schema, at) when is_map(value) do
    props = schema["properties"] || %{}

    missing =
      for k <- schema["required"] || [], not Map.has_key?(value, k), do: "#{at}.#{k}: missing"

    fields =
      Enum.flat_map(value, fn {k, v} ->
        case {Map.fetch(props, k), schema["additionalProperties"]} do
          {{:ok, s}, _} -> check(v, SpaceEnv.Spec.resolve(s), "#{at}.#{k}")
          {:error, false} -> ["#{at}.#{k}: not allowed"]
          {:error, s} when is_map(s) -> check(v, SpaceEnv.Spec.resolve(s), "#{at}.#{k}")
          {:error, _} -> []
        end
      end)

    missing ++ fields
  end

  defp object(_, _, _), do: []

  defp array(value, schema, at) when is_list(value) do
    items = SpaceEnv.Spec.resolve(schema["items"])

    too_many =
      case schema["maxItems"] do
        max when is_integer(max) and length(value) > max -> ["#{at}: more than #{max} items"]
        _ -> []
      end

    too_many ++
      (value
       |> Enum.with_index()
       |> Enum.flat_map(fn {v, i} -> check(v, items, "#{at}[#{i}]") end))
  end

  defp array(_, _, _), do: []

  defp bounds(value, schema, at) when is_number(value) do
    low = schema["minimum"]
    high = schema["maximum"]

    cond do
      is_number(low) and value < low -> ["#{at}: below the minimum #{low}"]
      is_number(high) and value > high -> ["#{at}: above the maximum #{high}"]
      true -> []
    end
  end

  defp bounds(value, schema, at) when is_binary(value) do
    len = String.length(value)

    cond do
      is_integer(schema["minLength"]) and len < schema["minLength"] -> ["#{at}: too short"]
      is_integer(schema["maxLength"]) and len > schema["maxLength"] -> ["#{at}: too long"]
      true -> []
    end
  end

  defp bounds(_, _, _), do: []
end
