# Contributing to DockAir

Thanks for your interest. DockAir is a Docker Engine API gateway for Apple Container, so most changes are about matching Docker's behavior on top of what Apple's runtime offers.

## Before you start

- Read the [compatibility contract](docs/COMPATIBILITY.md). It is the source of truth for what DockAir supports, and a change in behavior belongs there too.
- For a new Docker feature, open an issue first if it depends on something Apple Container does not expose yet. [Upstream tracking](docs/UPSTREAM.md) lists the known gaps.
- Docker behavior is checked against the Moby v26.1.0 source (Docker Engine API v1.45). Cite the file and lines you followed when the behavior is not obvious.

## Development setup

Requirements: macOS 26+, Apple Silicon, Xcode with Swift 6.2 or newer, the Docker CLI, Node.js 26 (`.nvmrc`), Bun 1.4.4 and [Apple Container 1.7.x](https://github.com/apple/container/releases/tag/1.7.1).

```sh
make build   # bin/dockair
make check   # formatting, Swift tests, offline Node.js and Bun tests
```

`make check` uses a fixture runtime and needs no running Apple service. Native tests create real microVMs; they are opt-in through `DOCKAIR_TEST_RUNTIME` and described in the [README](README.md#development-and-verification). The unfiltered native suite can pull images and garbage-collect Apple's shared image store, so prefer `make test-native FILTER=<test>` on a machine with resources you care about.

## Pull requests

- Keep one feature or fix per commit, with its code, unit tests and docs together.
- Add a test that fails without your change. Where a Docker client can drive the feature, prefer a test that runs the real Docker CLI against the gateway.
- Run `make check` and make sure it passes. Mention which native tests you ran, if any.
- New verification scripts and tests use TypeScript on Bun; existing JavaScript scripts stay on Node.js.
- Swift code is formatted with `swift format` (`make check` runs the strict lint).

## Reporting bugs

Include `dockair doctor` output, the Docker command or API request, what you expected and what happened. If you can, check whether the same operation fails with Apple's `container` CLI alone; several known failures are upstream defects.

For security issues, follow [SECURITY.md](SECURITY.md) instead of opening a public issue. The [code of conduct](CODE_OF_CONDUCT.md) applies to issues, pull requests and discussions.

## License

By contributing, you agree that your contributions are licensed under the [Apache License 2.0](LICENSE).
