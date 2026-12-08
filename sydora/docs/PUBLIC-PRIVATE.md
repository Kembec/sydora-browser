# Public engine, private forks

Sydora is meant to be forked. This repository is the **public engine**:
what everyone builds, free of anyone's personal data. Anyone who wants
their own signing, tools or experiments keeps a **private fork** on top of
it and pulls the engine's changes in.

```
OpenArch (dpfaffenbauer/OpenArch)       upstream, MIT
   │  merged on purpose (sync-upstream.sh)
   ▼
sydora-browser (this repo, public)      the engine: generic, documented, tested
   │  merged on purpose (git merge public/main)
   ▼
your private fork                       your identity, signing, tools, data-specific docs
```

## Rules

1. **Changes flow down, never up by accident.** OpenArch → Sydora → private
   fork. A change made in a private fork that is useful to everyone is
   re-done (or cherry-picked, after review) as a clean commit in the public
   repository, never pushed from the private clone.
2. **Nothing personal in the public repository**: no emails, Apple team or
   certificate ids, signing identities, home paths, profile or employer
   names, browsing data, keys or tokens. `sydora/dev/check-public.sh` checks
   this in CI and before every push (`sydora/dev/install-hooks.sh`), with
   your own patterns in `~/.config/sydora/leak-patterns.txt` (never
   committed).
3. **Identity is data, not code.** Everything that makes a build yours is in
   `sydora/identity.local.env`. The public repository ignores it; a private
   fork commits it. Scripts read identity only through `sydora/identity.env`.
4. **Secrets never live in any repository**: release keys, certificates,
   tokens stay in `~/.config/sydora/` and the keychain.

## Setting up a private fork

```sh
# 1. An empty PRIVATE repository on GitHub, e.g. you/sydora-private.
git clone https://github.com/Kembec/sydora-browser.git sydora-private
cd sydora-private
git remote rename origin public
git remote set-url --push public DISABLED-no-push-to-public   # the safety net
git remote add origin git@github.com:you/sydora-private.git

# 2. Your identity, committed in the private fork only.
cp sydora/identity.local.env.example sydora/identity.local.env
$EDITOR sydora/identity.local.env
git add -f sydora/identity.local.env && git commit -m "chore(private): identity"
git push -u origin main
```

Personal additions go in their own folder, e.g. `private/` (tools, notes,
scripts), so merges from the public repository never conflict with them.

## Pulling the engine's changes

```sh
git fetch public
git merge public/main        # conflicts only where you changed public files
CONFIG=release App/build.sh && sydora/dev/selftest.sh --import-test
```

## Giving something back

Make the change on a branch of a **public** clone (never in the private
one), run `sydora/dev/check-public.sh`, open a pull request.

## Data isolation on one Mac

A build's data folder and keychain item are named after `NAME`. Your
everyday build and a development build of the engine with the same `NAME`
would share them. `sydora/dev/run.sh` always runs with its own data folder
(`OPENARCH_DATA_DIR`), and the self-test uses "<NAME> SelfTest".
