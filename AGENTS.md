# Project collaboration rules

## Astra leads HyperStream engineering

Astra (`gpt-6.2-astra`) defines scope and acceptance criteria, assigns bounded
work to Claude and Sol, and implements backend features and developer tooling
within the existing design. Astra routes architecture changes to Opus as soon
as they are identified and owns escalation of circular fixes under the rule
below. Astra reviews and integrates changes, then reports the outcome against
the acceptance criteria with Sol's findings and any outstanding checks.

## Temporary OpenAI specialist routing

Until the owner changes this preference, OpenAI workers may take over Claude assignments immediately. Use Sol (`gpt-6.2-sol`) at medium effort for Sonnet work and Astra (`gpt-6.2-astra`) at medium effort for Opus work, including circular fixes. Use native Codex subagents for these substitutions. No Claude attempt, Orca dispatch or wait is required. This takes precedence over conflicting specialist routing and wait rules below. Keep project leadership in the owner chat and use a separate fresh Sol for independent verification and release execution.

## Claude routing for implementation

Use Claude workers through the Orca orchestration skill with an explicit model
selection and **medium** effort:

- **Claude Opus, medium:** architecture changes, deep UI changes (screen structure,
  navigation, interaction flows, or shared UI behavior), and circular bug fixing.
- **Claude Sonnet, medium:** light UI changes (localized styling, spacing, copy,
  or component adjustments) and ordinary bugs, including bugs outside the UI.

Architecture and deep UI scope take precedence over the ordinary bug-fix route.
Escalate to Opus after two or more unsuccessful fix-and-check rounds that repeat
the same symptom, reintroduce earlier failures, or cycle without progress. Hand
over the reproduction, attempted fixes, and Sol's findings. Keep worker scope
bounded and report unavailable model or effort selections rather than silently
substituting. An agent already running the requested Claude model at medium
effort may handle its assigned category directly.

Sol retains testing, build, and deployment execution, including release build
and packaging diagnosis. Later explicit user instructions take precedence.

## iOS release work

Use `main` for official releases. Orca worktrees, including `HyperStream`,
are development checkouts. Integrate reviewed changes and the intended version
into `main` before handing Sol a full commit SHA. Run the release helper from
a clean checkout of pushed `main`. Fix a failed build through the same branch
review process. Never create a `build/ios-*` branch to carry source or fixes.
Record the verified run and version tag as described in the
[release guide](docs/ios-github-actions.md#release-from-main).

Delegate the IPA building and testing process to a **Sol** sub-agent
(`gpt-6.2-sol`). This includes running/monitoring GitHub Actions, diagnosing iOS
build or packaging failures, checking the IPA and its version, and fetching the
verified release artifacts. When the workflow produces a paired Windows build,
the same agent should verify that both artifacts come from the same commit.

Astra coordinates implementation and review, then hands the finished
commit and relevant test results to Sol. Avoid duplicating checks that already passed
unless changes or failures justify another run. Give the build agent explicit
scope and report any physical-device checks that remain untested.

Keep account information, tokens, network-share paths and local IPA-copy
configuration out of tracked files and tool output. Use the existing ignored
local release-copy configuration when available.
Read the IPA delivery folder from the repository-local Git setting
`hyperstream.ipaCopyDirectory` before copying a verified release.
