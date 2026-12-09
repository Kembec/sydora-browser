# Security policy

## Reporting a vulnerability

Please report security problems privately, never in a public issue,
discussion or pull request:

1. Use GitHub's **"Report a vulnerability"** button on this repository's
   *Security* tab (a private advisory only the maintainers see).
2. If that button is not there, open an issue titled **"Security contact
   request"** with no details at all; a maintainer will answer with a
   private channel.

Include the Sydora version (Settings › Info), the macOS version, what an
attacker can do, and the steps to reproduce. Please do not test against
other people's data or accounts.

## What to expect

Sydora is a small project; these are commitments we can keep:

| Step | Target |
|---|---|
| Acknowledge the report | 3 working days |
| First assessment (valid? severity?) | 7 days |
| Fix or mitigation for Critical / High | as fast as possible; engine issues follow the Chromium targets in `sydora/security/STANDARD.md` |
| Public advisory | after a fixed release is available, crediting the reporter if they wish |

We do not pay bounties. We will not take legal action against good-faith
research that respects users' privacy and gives us time to fix.

## Scope

In scope: this repository's code (the Swift app, the Chromium layer in
`engine/chromium/`, the `sydora/` tooling and workflows) and Sydora's
releases and update channel. Vulnerabilities in Chromium itself belong to
the Chromium project (https://www.chromium.org/Home/chromium-security/reporting-security-bugs/);
tell us too if Sydora's engine is behind on the fix.

## How Sydora is secured

The security and privacy standard, its controls and the threat model:
[`sydora/security/STANDARD.md`](sydora/security/STANDARD.md).
