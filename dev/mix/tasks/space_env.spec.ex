defmodule Mix.Tasks.SpaceEnv.Spec do
  @shortdoc "Copies the OpenAPI spec from the AgentSpaces repository into priv/"
  @moduledoc """
  The spec's source is `public/site/static/space-env/openapi.yaml` in the AgentSpaces
  repository (served at https://docs.agent-spaces.eu/space-env/openapi.yaml); the library
  carries it as `priv/openapi.json`.

      mix space_env.spec           # rewrite priv/openapi.json from the YAML
      mix space_env.spec --check   # fail when priv/openapi.json differs from the YAML

  Outside the AgentSpaces repository (the GitHub mirror) there is no YAML and both do
  nothing.
  """

  use Mix.Task

  @source Path.expand(
            "../public/site/static/space-env/openapi.yaml",
            File.cwd!() |> Path.dirname()
          )
  @target "priv/openapi.json"

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [check: :boolean, source: :string])
    source = opts[:source] || @source

    if File.exists?(source) do
      Application.ensure_all_started(:yaml_elixir)
      spec = source |> YamlElixir.read_from_file!() |> stringify()
      sync(spec, source, opts[:check])
    else
      Mix.shell().info("No #{source}: nothing to sync.")
    end
  end

  defp sync(spec, source, true) do
    current = @target |> File.read!() |> Jason.decode!()

    if current != spec do
      Mix.raise("#{@target} differs from #{source}: run mix space_env.spec")
    end
  end

  defp sync(spec, _source, _) do
    File.write!(@target, Jason.encode_to_iodata!(spec, pretty: true))
    Mix.shell().info("Wrote #{@target}")
  end

  # YAML may give integer keys ('200' unquoted) and atoms; JSON has strings.
  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other
end
