# Security policy

## Supported versions

Only the latest release on `main` receives fixes. DockAir supports one Apple Container minor version at a time; see the [README](README.md) for the current target.

## Reporting a vulnerability

Please do not open a public issue. Report it privately through GitHub's **Report a vulnerability** button on the repository's **Security** tab.

Include the DockAir and Apple Container versions (`dockair status` prints both), steps to reproduce, and the impact you observed. You should get an acknowledgement within a week.

## Scope

In scope are problems in DockAir itself, for example:

- access to the gateway socket by another local user;
- archive, build-context or copy handling that reads or writes host files outside the intended path;
- container options that give a workload more host access than Docker would.

Defects in Apple Container, Apple's Virtualization framework or the Docker CLI should be reported to those projects. If you are unsure, report it here and we will help route it.
