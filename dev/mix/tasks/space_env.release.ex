defmodule Mix.Tasks.SpaceEnv.Release do
  @shortdoc "Prints the next version to release, or nothing when there is nothing new"
  @moduledoc """
  Compares this checkout with the latest release of `space_env` on hex.pm and prints the
  version the next release gets, with the reason on stderr; prints nothing when the package
  would not change.

      mix space_env.release
      mix space_env.release --against path/to/unpacked/release   # no hex.pm
      mix space_env.release --output next                         # for scripts

  With `--output FILE` it writes the version on the first line of FILE and the reason on
  the second (an empty first line: nothing to release), as `scripts/release.sh` reads it:
  mix's own output (compiling, fetching) goes to stdout as well, so stdout is no place to
  read a version from.

  The bump (`SpaceEnv.Release.bump/2`): an incompatible API change is a major version
  (minor while below 1.0), any other change of the API's shape a minor one (patch below
  1.0), and a change to the descriptions or the library's code a patch. The version is
  checked to be a plain `X.Y.Z` above the previous release's before it is given out.
  """

  use Mix.Task

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [against: :string, output: :string])

    previous =
      case opts[:against] do
        nil -> SpaceEnv.Release.latest_from_hex("space_env")
        dir -> SpaceEnv.Release.read_dir(dir)
      end

    if previous && !previous.version,
      do: Mix.raise("The previous release has no version (no VERSION in #{opts[:against]}).")

    {version, reason} =
      case SpaceEnv.Release.next(previous, SpaceEnv.Release.read_dir(".")) do
        nil -> {"", "Nothing changed since #{previous.version}."}
        {version, reason} -> {check!(version, previous), reason}
      end

    IO.puts(:stderr, reason)
    if version != "", do: IO.puts(version)

    if path = opts[:output] do
      File.write!(path, version <> "\n" <> String.replace(reason, "\n", " ") <> "\n")
    end
  end

  defp check!(version, previous) do
    unless version =~ ~r/\A(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)\z/,
      do: Mix.raise("Not a release version: #{inspect(version)}.")

    if previous && Version.compare(version, previous.version) != :gt,
      do: Mix.raise("#{version} is not above the latest release, #{previous.version}.")

    version
  end
end
