defmodule SpaceEnv.ReleaseScriptTest do
  # scripts/release.sh against a local mirror and a stand-in for mix that behaves like the
  # real one where it matters: its own output (compiling) on stdout before the task's, the
  # version in the task's --output file, and hex.publish (logged, with what it would ship).
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @mix """
  #!/usr/bin/env bash
  set -euo pipefail
  echo "Compiling 8 files (.ex)"
  echo "Generated space_env app"
  case "$1" in
    space_env.release)
      mirror=none
      for ((i = 2; i <= $#; i++)); do
        if [[ "${!i}" == --mirror ]]; then j=$((i + 1)); mirror=$(cat "${!j}/VERSION"); fi
      done
      echo "space_env.release mirror=$mirror" >> "$STUB_LOG"
      echo "$STUB_REASON" >&2
      [[ -z "${STUB_VERSION:-}" ]] || echo "$STUB_VERSION"
      for ((i = 2; i <= $#; i++)); do
        if [[ "${!i}" == --output ]]; then
          j=$((i + 1)); printf '%s\\n%s\\n' "${STUB_VERSION:-}" "$STUB_REASON" > "${!j}"
        fi
      done ;;
    hex.publish)
      tags=$(git ls-remote --tags "$GITHUB_MIRROR_URL" | grep -vc '\\^{}' || true)
      echo "hex.publish ${*:2} version=$(cat VERSION) tags=$tags" >> "$STUB_LOG"
      if [[ "$2" != --dry-run && -n "${STUB_PUBLISH_FAIL:-}" ]]; then exit 1; fi
      if [[ "$2" != --dry-run && -n "${STUB_STAGED:-}" ]]; then
        echo "Package staged for approval at https://hex.pm/dashboard/staged-releases/hexpm/space_env/$(cat VERSION) (expires at 2026-12-31T16:45:52Z)"
        echo "Documentation staged for approval at https://hex.pm/dashboard/staged-releases/hexpm/space_env/$(cat VERSION) (expires at 2026-12-31T16:45:52Z)"
      fi ;;
    *) echo "unexpected: mix $*" >&2; exit 2 ;;
  esac
  """

  setup %{tmp_dir: tmp} do
    pkg = Path.join(tmp, "pkg")

    File.mkdir_p!(pkg)

    for entry <- (Mix.Project.config()[:package][:files] -- ["VERSION"]) ++ ["scripts"],
        do: File.cp_r!(entry, Path.join(pkg, entry))

    File.write!(Path.join(tmp, "bin/mix") |> tap(&File.mkdir_p!(Path.dirname(&1))), @mix)
    File.chmod!(Path.join(tmp, "bin/mix"), 0o755)

    mirror = Path.join(tmp, "mirror.git")
    {_, 0} = System.cmd("git", ["init", "--quiet", "--bare", "-b", "main", mirror])

    env = [
      {"PATH", Path.join(tmp, "bin") <> ":" <> System.get_env("PATH")},
      # No git identity, like CI's runner.
      {"HOME", tmp},
      {"GIT_CONFIG_NOSYSTEM", "1"},
      {"XDG_CONFIG_HOME", tmp},
      {"HEX_API_KEY", "test"},
      {"GITHUB_MIRROR_TOKEN", "test"},
      {"GITHUB_MIRROR_URL", mirror},
      {"STUB_LOG", Path.join(tmp, "mix.log")},
      {"STUB_REASON", "The library changed."},
      {"STUB_PUBLISH_FAIL", nil},
      {"STUB_STAGED", nil}
    ]

    %{pkg: pkg, mirror: mirror, env: env, log: Path.join(tmp, "mix.log")}
  end

  defp release(ctx, version, env \\ []) do
    System.cmd("bash", ["scripts/release.sh"],
      cd: ctx.pkg,
      env: [{"STUB_VERSION", version} | ctx.env] ++ env,
      stderr_to_stdout: true
    )
  end

  defp tags(ctx), do: git(ctx, ["tag"]) |> String.split()

  defp git(ctx, args) do
    {out, 0} = System.cmd("git", ["--git-dir", ctx.mirror | args])
    out
  end

  defp log(ctx) do
    case File.read(ctx.log) do
      {:ok, log} -> String.split(log, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp publishes(ctx), do: Enum.filter(log(ctx), &String.starts_with?(&1, "hex.publish"))

  test "the version is read past mix's own output, checked, then tagged and published", ctx do
    assert {_, 0} = release(ctx, "0.3.2")
    assert tags(ctx) == ["v0.3.2"]
    assert git(ctx, ["show", "v0.3.2:VERSION"]) == "0.3.2\n"
    assert git(ctx, ["log", "-1", "--format=%an", "v0.3.2"]) == "AgentSpaces CI\n"

    assert publishes(ctx) == [
             "hex.publish --dry-run --yes version=0.3.2 tags=0",
             "hex.publish --yes version=0.3.2 tags=1"
           ]
  end

  test "nothing to release: nothing tagged or published", ctx do
    assert {out, 0} = release(ctx, "")
    assert out =~ "Nothing to release: The library changed."
    assert tags(ctx) == []
    assert publishes(ctx) == []
  end

  for bad <- ["0.3", "v0.3.2", "0.3.2-rc.1", "0.03.2"] do
    test "a version that is not X.Y.Z (#{bad}) stops before anything is tagged", ctx do
      assert {out, status} = release(ctx, unquote(bad))
      assert status != 0
      assert out =~ "Not a release version"
      assert tags(ctx) == []
      assert publishes(ctx) == []
    end
  end

  test "a version tagged on GitHub with other content is not published", ctx do
    assert {_, 0} = release(ctx, "0.3.2")
    File.write!(Path.join(ctx.pkg, "README.md"), "Changed.\n", [:append])

    assert {out, status} = release(ctx, "0.3.2")
    assert status != 0
    assert out =~ "already on GitHub with other content"
    assert Enum.count(publishes(ctx), &String.starts_with?(&1, "hex.publish --yes")) == 1
  end

  test "after a failed publish, a run with the same content publishes the tagged version",
       ctx do
    assert {_, status} = release(ctx, "0.3.2", [{"STUB_PUBLISH_FAIL", "1"}])
    assert status != 0
    assert tags(ctx) == ["v0.3.2"]

    assert {out, 0} = release(ctx, "0.3.2")
    assert out =~ "v0.3.2 is already on GitHub."
    assert List.last(publishes(ctx)) == "hex.publish --yes version=0.3.2 tags=1"
  end

  test "the version is picked against the mirror's latest tag too", ctx do
    assert {_, 0} = release(ctx, "0.1.0")
    assert "space_env.release mirror=none" in log(ctx)

    # Tags that are not a release do not count, the highest release does.
    git(ctx, ["tag", "v0.0.9", "v0.1.0"])
    git(ctx, ["tag", "vnext", "v0.1.0"])
    File.write!(Path.join(ctx.pkg, "README.md"), "Changed.\n", [:append])
    assert {_, 0} = release(ctx, "0.1.1")
    assert "space_env.release mirror=0.1.0" in log(ctx)

    File.write!(Path.join(ctx.pkg, "README.md"), "Again.\n", [:append])
    assert {_, 0} = release(ctx, "0.1.2")
    assert "space_env.release mirror=0.1.1" in log(ctx)
  end

  test "a publish hex.pm stages for approval says so", ctx do
    assert {out, 0} = release(ctx, "0.1.1", [{"STUB_STAGED", "1"}])
    # hex.pm stages the package and its docs, each with the link: the job gives it once.
    assert out =~
             "space_env 0.1.1 is staged on hex.pm: it goes out once approved at " <>
               "https://hex.pm/dashboard/staged-releases/hexpm/space_env/0.1.1\n"

    refute out =~ ~r/^https:/m
  end
end
