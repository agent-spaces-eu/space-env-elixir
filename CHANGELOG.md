# Changelog

Releases are made by CI from the AgentSpaces repository whenever the space-env socket API
or this library changes (`scripts/release.sh`): an incompatible API change is a major
version (minor while below 1.0), another change of the API a minor one (patch below 1.0),
and a change to the descriptions or the library a patch. Each release's notes are the
reason CI gave for it, on the GitHub release.

## 0.1.0

- First release: a client generated from the space-env OpenAPI spec, and `SpaceEnv.Mock`,
  a mock of the API for development and tests.
