# Contributing to Sydora

Thanks for helping. Sydora is a developer-focused fork of
[OpenArch](https://github.com/dpfaffenbauer/OpenArch); fixes that are not
Sydora-specific are often better sent upstream.

## Before you start

```sh
sydora/dev/doctor.sh          # environment
sydora/dev/install-hooks.sh   # leak check before every push
sydora/dev/run.sh             # build and run with an isolated data folder
```

## Changes

- Keep changes outside `sydora/` small and marked (a `// Sydora:` comment
  where behaviour differs from OpenArch), so upstream merges stay easy.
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
