defmodule SpaceEnv.MixProject do
  use Mix.Project

  @source_url "https://github.com/agent-spaces-eu/space-env-elixir"
  @docs_url "https://docs.agent-spaces.eu"

  # CI writes VERSION when it releases (scripts/release.sh, from the API's changes since the
  # last release on hex.pm); a checkout without one is a development build.
  @version (case File.read(Path.join(__DIR__, "VERSION")) do
              {:ok, v} -> String.trim(v)
              {:error, _} -> "0.0.0-dev"
            end)

  def project do
    [
      app: :space_env,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "Client for the AgentSpaces space-env socket API, the API programs inside an " <>
          "AgentSpaces machine use to reach the platform, generated from its OpenAPI spec, " <>
          "with a mock backend for development and tests.",
      package: package(),
      docs: docs(),
      name: "SpaceEnv",
      source_url: @source_url,
      homepage_url: @docs_url
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  # dev/ holds the maintainers' tasks (the spec sync and the release plan): not in the package.
  defp elixirc_paths(:test), do: ["lib", "dev", "test/support"]
  defp elixirc_paths(:dev), do: ["lib", "dev"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:req, "~> 0.5"},
      {:plug, "~> 1.16"},
      {:bandit, "~> 1.6", optional: true},
      {:yaml_elixir, "~> 2.11", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      files: ~w(lib priv mix.exs README.md LICENSE CHANGELOG.md VERSION .formatter.exs),
      links: %{
        "Documentation" => @docs_url,
        "space-env reference" => "#{@docs_url}/reference/space-env/",
        "OpenAPI spec" => "#{@docs_url}/space-env/openapi.yaml",
        "GitHub" => @source_url
      }
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md"],
      source_ref: "v#{@version}",
      groups_for_modules: [
        API: [
          SpaceEnv.Identity,
          SpaceEnv.Messages,
          SpaceEnv.Topics,
          SpaceEnv.Machines,
          SpaceEnv.Meta,
          SpaceEnv.Agents,
          SpaceEnv.Tools,
          SpaceEnv.Files,
          SpaceEnv.Buckets,
          SpaceEnv.Credentials,
          SpaceEnv.Git,
          SpaceEnv.WebPortal,
          SpaceEnv.Services
        ],
        Mock: [SpaceEnv.Mock, SpaceEnv.Mock.Plug],
        Internals: [SpaceEnv.Spec, SpaceEnv.Schema, SpaceEnv.Error]
      ]
    ]
  end
end
