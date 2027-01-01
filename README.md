# SpaceEnv

An Elixir client for the [AgentSpaces](https://agent-spaces.eu) **space-env socket API**:
the API that programs inside an AgentSpaces machine use to reach the platform. It is
generated from the API's [OpenAPI spec](https://docs.agent-spaces.eu/space-env/openapi.yaml)
and comes with a **mock backend**, so you can develop and test outside a machine.

With it, an Elixir program (or an agent written in Elixir) inside a machine can:

- send messages to agents, machines and people, receive them, and schedule them for later;
- publish to topics and subscribe to them;
- create, fork, resize, sleep and wake machines, and keep checkpoints of them;
- label machines with metadata and find them by it;
- store files in buckets and hand out links to them;
- read the space's credentials, or ask a person for one;
- run long-lived services inside the machine;
- put the machine on the internet behind a web portal, and manage its accounts.

## Links

- [AgentSpaces documentation](https://docs.agent-spaces.eu)
- [space-env reference](https://docs.agent-spaces.eu/reference/space-env/): the `space-env`
  command, a thin client of the same API, and the socket's route table
- [The OpenAPI spec](https://docs.agent-spaces.eu/space-env/openapi.yaml): every operation,
  with descriptions written for people and agents alike
- [API docs of this library](https://hexdocs.pm/space_env)
- [Source](https://github.com/agent-spaces-eu/space-env-elixir), a mirror of `sdk/elixir` in
  the AgentSpaces repository, where changes are made

## Installation

```elixir
def deps do
  [
    {:space_env, "~> 0.1"}
  ]
end
```

## Usage

Inside a machine, the API is served on the Unix socket `/run/space-env/api.sock`. There is
no API key: the platform knows which machine a call comes from, and what it may do follows
from that machine's grants.

```elixir
client = SpaceEnv.new()

# Who am I, and what may I do?
{:ok, me} = SpaceEnv.Identity.whoami(client)
me["vm"]       #=> "issue-42"
me["space"]    #=> "acme/webshop"

# Send an agent a task...
{:ok, _message} =
  SpaceEnv.Messages.send_message(client, %{
    to: "agent:reviewer",
    type: "agent",
    payload: %{role: "ROLE_USER", parts: [%{text: "Please review MR !42"}]}
  })

# ...and wait up to 60 s for an answer.
case SpaceEnv.Messages.receive_message(client, %{types: ["agent"], timeout_s: 60}) do
  {:ok, %{"message" => nil}} -> :nothing_yet
  {:ok, %{"message" => message}} -> handle(message)
  {:error, %SpaceEnv.Error{retry: true}} -> :try_again
end

# Remind yourself tomorrow morning.
SpaceEnv.Messages.create_schedule!(client, %{
  cron: "0 8 * * *",
  label: "Morning check",
  payload: %{role: "ROLE_USER", parts: [%{text: "Check last night's builds"}]}
})

# Keep the machine awake while a long job runs.
SpaceEnv.Identity.acquire_wakelock!(client, %{name: "nightly-build", for_s: 3600})
```

Every operation of the spec is a function in the module named after its tag
(`SpaceEnv.Messages`, `SpaceEnv.Machines`, `SpaceEnv.Buckets`, ...), named after its
`operationId`. A function takes the client, the path parameters in order, a map of
parameters (query and header parameters by name, the rest becomes the JSON body) and Req
options. It answers `{:ok, body}` or `{:error, %SpaceEnv.Error{}}`; the `!` variant raises.

`SpaceEnv.call/5` calls any operation by its `operationId`, and
`SpaceEnv.Spec.operations/0` lists them all with their descriptions: an agent can discover
the API at run time.

### Errors

An error has a stable `code` (`not_found`, `forbidden`, `invalid`, `quota`, `unavailable`,
...), a `message` to read, and `retry`: true when the same call may succeed later, for
example while the platform restarts during a release. Repeat reads and receives; check
before repeating a call that changes something, since it may already have taken effect.

## The mock backend

Outside a machine there is no socket. `SpaceEnv.Mock` is an in-memory mock of the whole
API: every operation answers in the shape the spec gives, the common ones with state
(messages, schedules, topics, machines, checkpoints, metadata, wakelocks, buckets,
credentials, services, web portal accounts), and requests that break the spec are
refused as the platform refuses them.

```elixir
{:ok, mock} = SpaceEnv.Mock.start_link(vm: "issue-42", space: "acme/webshop",
                                        secrets: %{"OPENAI_API_KEY" => "sk-test"})
client = SpaceEnv.new(mock: mock)

# Play the other side: deliver a message to "this machine"...
SpaceEnv.Mock.deliver(mock, %{
  "from" => "agent:planner",
  "type" => "agent",
  "payload" => %{"role" => "ROLE_USER", "parts" => [%{"text" => "Build it"}]}
})

{:ok, %{"message" => %{"payload" => _}}} = SpaceEnv.Messages.receive_message(client, %{})

# ...and see what your code sent.
SpaceEnv.Mock.sent(mock)
```

To try a program that speaks to the socket itself (or the `space-env` command, or `curl`),
serve the mock on a Unix socket; this needs the optional `:bandit` dependency:

```elixir
{:ok, _} = SpaceEnv.Mock.serve(mock, socket: "/tmp/space-env.sock")
```

```sh
curl -s --unix-socket /tmp/space-env.sock http://space-env/v1/whoami
SPACE_ENV_SOCKET=/tmp/space-env.sock mix run my_agent.exs
```

## Versions

The library follows the API. Each release is made by CI from the AgentSpaces repository
when the spec or the library changed since the last one: an incompatible API change is a
major version (minor while below 1.0), any other change to the API a minor one (patch
below 1.0), and a change to the descriptions or the library a patch. Incompatible is what
the API's own breaking-change check finds between the two releases' specs (`oasdiff`, in
the AgentSpaces repository's CI): below 1.0 the API may still change incompatibly, and its
version then goes up a minor too; from 1.0 it only grows.
`SpaceEnv.Spec.api_version/0` gives the API version the release was built from.

## Development

The spec's source is `public/site/static/space-env/openapi.yaml` in the AgentSpaces
repository; a test there keeps it in step with the socket's route table (vmagent). After a
change to it:

```sh
mix space_env.spec   # copy it into priv/openapi.json
mix test             # every operation against the mock, answers checked against the spec
```

`mix space_env.release` prints the version the next release would get, and why. It runs
the breaking-change check, `scripts/ci/space-env-spec-check.sh` of the AgentSpaces
repository (or the script `SPACE_ENV_SPEC_CHECK` names), when the spec changed.

### Releases

`sdk-elixir:release` (in the AgentSpaces repository's CI, on main) runs
`scripts/release.sh`: it picks the version, pushes this directory to the GitHub mirror with
the tag `vX.Y.Z`, and publishes the package and its docs to hex.pm. It needs the CI/CD
variables `HEX_API_KEY` and `GITHUB_MIRROR_TOKEN` (protected, masked, environment
`sdk-release`) and does nothing without them. The version counts from the latest release on
hex.pm or the mirror's latest tag, whichever is higher: hex.pm may hold a publish for
approval on its dashboard (staged), and the job then says so; the tag stands for it until
it is approved. Before it tags anything it checks the version is a plain `X.Y.Z` above the
latest release and not on hex.pm yet, and builds the package (`mix hex.publish --dry-run`);
a tag already on the mirror is reused only when it holds the same files, so a release that
failed to publish is retried and never published from other content.

## License

Apache License 2.0, see [LICENSE](https://github.com/agent-spaces-eu/space-env-elixir/blob/main/LICENSE).
