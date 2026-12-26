#!/usr/bin/env bash
# release.sh — releases space_env when it changed since its latest release, on hex.pm or the
# GitHub mirror's latest tag, whichever is higher: picks the version (mix space_env.release,
# which also checks hex.pm does not have it yet), pushes the library to its GitHub mirror
# with a tag, and publishes it to hex.pm with its docs. hex.pm may stage the publish for
# approval (on its dashboard) instead: the tag counts as the release from then on, so the
# next change gets the version after it. Run by CI on main (sdk-elixir:release), from
# sdk/elixir. Does nothing until the mirror and hex.pm are set up:
#
#   HEX_API_KEY          a hex.pm key allowed to publish space_env
#   GITHUB_MIRROR_TOKEN  a GitHub token that may push to $GITHUB_MIRROR
#   GITHUB_MIRROR        owner/repo (default agent-spaces-eu/space-env-elixir)
#   GITHUB_MIRROR_URL    the mirror's git URL instead (the tests: a local repository)
#
# Idempotent: a version already tagged on GitHub with this content is not pushed again, and
# once hex.pm or the mirror has it, there is nothing to release. A version that is not a
# plain X.Y.Z, a version hex.pm already has, a package that does not build, or a tag already
# on GitHub with other content stops it before anything is pushed or published.
set -euo pipefail

mirror=${GITHUB_MIRROR:-agent-spaces-eu/space-env-elixir}

if [[ -z "${HEX_API_KEY:-}" || -z "${GITHUB_MIRROR_TOKEN:-}" ]]; then
  echo "HEX_API_KEY or GITHUB_MIRROR_TOKEN is not set: not releasing."
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The mirror first: its latest release tag counts as much as hex.pm's latest release.
url=${GITHUB_MIRROR_URL:-"https://x-access-token:${GITHUB_MIRROR_TOKEN}@github.com/${mirror}.git"}
git clone --quiet "$url" "$work/mirror"
released=$(git -C "$work/mirror" tag -l 'v*' --sort=-v:refname |
  { grep -E '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || true; } | sed -n 1p)
against=()
if [[ -n "$released" ]]; then
  mkdir "$work/released"
  git -C "$work/mirror" archive "$released" | tar -C "$work/released" -xf -
  against=(--mirror "$work/released")
fi

# The version from the file the task writes, not its stdout: mix prints its own output
# (compiling, fetching) there too.
mix space_env.release "${against[@]}" --output "$work/next"
version=$(sed -n 1p "$work/next")
reason=$(sed -n 2p "$work/next")
if [[ -z "$version" ]]; then
  echo "Nothing to release: $reason"
  exit 0
fi
if ! [[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
  echo "Not a release version: '$version'. Nothing tagged or published." >&2
  exit 1
fi
echo "Releasing space_env $version: $reason"
echo "$version" > VERSION

# The package as hex.pm will get it, checked (version, metadata, files) before the tag.
mix hex.publish --dry-run --yes

# The mirror: this directory as it is published (no build output), committed and tagged.
find "$work/mirror" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
tar --exclude=./_build --exclude=./deps --exclude=./doc --exclude=./tmp --exclude=./cover --exclude='./space_env-*.tar' -cf - . |
  tar -C "$work/mirror" -xf -
git -C "$work/mirror" add -A
if tagged=$(git -C "$work/mirror" rev-parse -q --verify "refs/tags/v$version^{tree}"); then
  if [[ "$tagged" != "$(git -C "$work/mirror" write-tree)" ]]; then
    echo "v$version is already on GitHub with other content: not publishing it." >&2
    exit 1
  fi
  echo "v$version is already on GitHub."
else
  # The commit's and the annotated tag's author: CI's runner has no git identity.
  export GIT_AUTHOR_NAME="AgentSpaces CI" GIT_AUTHOR_EMAIL="ci@agent-spaces.eu"
  export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
  git -C "$work/mirror" commit --quiet --allow-empty -m "space_env $version" -m "$reason" \
    -m "From ${CI_PROJECT_URL:-the AgentSpaces repository} ${CI_COMMIT_SHA:-}"
  git -C "$work/mirror" tag -a "v$version" -m "space_env $version: $reason"
  git -C "$work/mirror" push --quiet origin HEAD:main "v$version"
fi

mix hex.publish --yes | tee "$work/publish"
if staged=$(grep -o 'https://hex.pm/dashboard/staged-releases/[^ ]*' "$work/publish" | sed -n 1p); [[ -n "$staged" ]]; then
  echo "space_env $version is staged on hex.pm: it goes out once approved at $staged"
fi
