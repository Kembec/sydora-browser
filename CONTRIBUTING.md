# Contributing to Sydora

Thanks for helping. Sydora is a browser for developers on its own
Chromium engine.

## Before you start

```sh
sydora/dev/doctor.sh          # environment
sydora/dev/install-hooks.sh   # leak check before every push
sydora/dev/run.sh             # build and run with an isolated data folder
```

## Changes

- Chromium updates and changes to `engine/chromium/` follow the
  [Chromium update protocol](sydora/docs/ENGINE.md).
- Commits: [Conventional Commits](https://www.conventionalcommits.org/)
  (`feat:`, `fix:`, `perf:`, `docs:`, `chore:`), one concern per commit.
- Behaviour changes come with a self-test check (`App/Sources/OpenArch/SelfTest*.swift`)
  and pass `sydora/dev/selftest.sh --import-test`.
- Performance claims come with a measurement (before/after, how measured).
- Never commit personal data, browsing data, keys or tokens:
  `sydora/dev/check-public.sh` must say `clean`.

## Pull requests

Describe what changed, why, and how you tested it. CI lints, scans for
leaks, and on PRs builds and runs the self-tests on macOS.
