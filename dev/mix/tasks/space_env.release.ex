defmodule Mix.Tasks.SpaceEnv.Release do
  @shortdoc "Prints the next version to release, or nothing when there is nothing new"
  @moduledoc """
  Compares this checkout with the latest release of `space_env` on hex.pm and prints the
  version the next release gets, with the reason on stderr; prints nothing when the package
  would not change.

      mix space_env.release
      mix space_env.release --against path/to/unpacked/release   # no hex.pm
      mix space_env.release --output next                         # for scripts
      mix space_env.release --mirror path/to/latest/tag           # GitHub too

  The previous release is the latest on hex.pm (or `--against`), or the latest tag on the
  GitHub mirror (`--mirror`, unpacked) when that is higher: the mirror is tagged before
  hex.pm gets the package, and hex.pm may hold a publish for approval (staged) for days, so
  hex.pm alone would hand out a version the mirror already has with other content.

  With `--output FILE` it writes the version on the first line of FILE and the reason on
  the second (an empty first line: nothing to release), as `scripts/release.sh` reads it:
  mix's own output (compiling, fetching) goes to stdout as well, so stdout is no place to
  read a version from.

  The bump (`SpaceEnv.Release.bump/3`): an incompatible API change is a major version
  (minor while below 1.0), any other change of the API's shape a minor one (patch below
  1.0), and a change to the descriptions or the library's code a patch. Incompatible is
  what the space-env API's breaking-change check says (`SpaceEnv.Release.breaks/2`: the
  AgentSpaces repository's `scripts/ci/space-env-spec-check.sh`, and its pinned oasdiff),
  from the previous release's spec to this one. The version is
  checked to be a plain `X.Y.Z` above the previous release's, and not on hex.pm yet (unless
  `--against`: no hex.pm at all), before it is given out.
  """

  use Mix.Task

  @impl true
  def run(args) do
    {opts, _} =
      OptionParser.parse!(args,
        strict: [against: :string, mirror: :string, output: :string]
      )

    previous =
      case opts[:against] do
        nil -> SpaceEnv.Release.latest_from_hex("space_env")
        dir -> SpaceEnv.Release.read_dir(dir)
      end

    if previous && !previous.version,
      do: Mix.raise("The previous release has no version (no VERSION in #{opts[:against]}).")

    previous = latest(previous, opts[:mirror] && SpaceEnv.Release.read_dir(opts[:mirror]))

    current = SpaceEnv.Release.read_dir(".")
    breaks = if previous, do: SpaceEnv.Release.breaks(previous.spec, current.spec), else: []

    {version, reason} =
      case SpaceEnv.Release.next(previous, current, breaks) do
        nil -> {"", "Nothing changed since #{previous.version}."}
        {version, reason} -> {check!(version, previous, !opts[:against]), reason}
      end

    IO.puts(:stderr, reason)
    if version != "", do: IO.puts(version)

    if path = opts[:output] do
      File.write!(path, version <> "\n" <> String.replace(reason, "\n", " ") <> "\n")
    end
  end

  # The higher of hex.pm's and the mirror's latest release; the mirror's on a tie, as it is
  # what was tagged.
  defp latest(hex, nil), do: hex

  defp latest(_hex, %{version: nil}),
    do: Mix.raise("The mirror's latest release has no version (no VERSION).")

  defp latest(nil, mirror), do: mirror

  defp latest(hex, mirror),
    do: if(Version.compare(hex.version, mirror.version) == :gt, do: hex, else: mirror)

  defp check!(version, previous, hex?) do
    unless version =~ ~r/\A(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)\z/,
      do: Mix.raise("Not a release version: #{inspect(version)}.")

    if previous && Version.compare(version, previous.version) != :gt,
      do: Mix.raise("#{version} is not above the latest release, #{previous.version}.")

    if hex? and SpaceEnv.Release.on_hex?("space_env", version),
      do: Mix.raise("#{version} is already on hex.pm.")

    version
  end
end
