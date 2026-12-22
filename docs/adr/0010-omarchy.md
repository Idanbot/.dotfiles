# ADR 0010. Native Omarchy workstation

Status is accepted.

## Context

An existing Omarchy workstation already owns its desktop, shell integration,
editor defaults and package sources. Its [base package list](https://github.com/basecamp/omarchy/blob/master/install/omarchy-base.packages)
overlaps the Ubuntu tool selection. The [stable pacman configuration](https://github.com/basecamp/omarchy/blob/master/default/pacman/pacman-stable.conf)
also gives repositories different signature policies.

## Decision

Extend the [single orchestrator](0002-observable-orchestrator.md) with an
explicit local-checkout profile. Require the existing Omarchy installation,
select native mappings from the section registry and inspect the whole
proposed transaction before invoking pacman. Use only trusted, signed Arch
packages. Preserve commands already available on PATH and fail if the plan
requires replacing installed packages.

Use the shared private run plan, lock, checkpoints, summaries and helper
ownership checks. Limit file publication to the three standalone helpers in
the [operations handbook](../handbook.md#omarchy-workstation). Keep the
Ubuntu version policy, section templates and full Chezmoi apply separate.

## Consequences

Omarchy continues to own updates and desktop integration. Package changes
remain visible in pacman. Backup and restore cover helper files. Required
CI exercises a real Arch package transaction with synthetic Omarchy markers.
A live graphical session requires a separate workstation or VM check.
