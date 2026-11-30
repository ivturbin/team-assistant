---
name: parallel-issue-workflow
description: Use when running several GitHub Issues concurrently with AI teams in this repository (orchestrator, git worktrees, tmux, agent:* labels). For a single Issue, keep using `issue-workflow`.
---

# Parallel Issue workflow (AI team orchestrator)

This skill complements `issue-workflow`: the single-Issue flow (Plan → approval → Build →
PR) remains unchanged and fully supported. This flow adds a local orchestrator
(`scripts/agents/orchestrate.sh`) that runs up to three Issues concurrently, each in an
isolated git worktree, a single OpenCode session, and a dedicated tmux window.

Role rename: the stage formerly called `Planner` is now **Architect**. Labels and states
keep their agreed names (`agent:planning`, state `planning`) because they denote the
stage, not the role.

## Team model

- **Architect** (`issue-architect`, primary agent) — investigates the Issue and project
  architecture, analyzes alternatives, proposes the technical decision, risks, plan and
  acceptance criteria. Publishes the plan as an Issue comment with the marker
  `<!-- agent-plan issue=N revision=R -->`. Read-only otherwise.
- **Human** — approves a specific plan revision by adding the label `agent:approved`.
  Only a human ever sets `agent:approved`. Only a human merges PRs.
- **Coder** (`issue-coder`, primary agent, same OpenCode session as Architect) —
  implements strictly the approved revision. Before editing it re-verifies the revision
  and labels itself; on material deviation it stops with
  `<!-- agent-stop issue=N kind=replan -->` instead of inventing decisions.
- **Orchestrator** (`scripts/agents/orchestrate.sh`, bash) — worktrees, sessions, tmux
  windows, `agent:*` stage labels (never human labels), state transitions, dependency
  checks. Never merges, never runs destructive git commands, never deletes worktrees
  with changes.
- **Reviewer** — a future independent agent with its own session/context and automatic
  Coder↔Reviewer cycles (max 3 iterations, then `agent:blocked`) is deliberately NOT
  part of this workflow; it will be introduced by a separate follow-up Issue created
  after this system is merged. Until then PR review labels are set by a human or an
  external reviewer.

## Pipeline and labels

`ready → planning → plan-review → approved (human) → implementing → pr-ready →
review → changes-requested / ready-to-merge → merge (human) → done`

| Label | Set by |
| --- | --- |
| `agent:ready` | human or orchestrator (queue marker; optional) |
| `agent:planning`, `agent:plan-review`, `agent:implementing`, `agent:pr-ready`, `agent:done`, `agent:blocked` | orchestrator |
| `agent:approved` | only human |
| `agent:review`, `agent:changes-requested`, `agent:ready-to-merge` | human / external reviewer |

Rules:
- Explicitly passed issue numbers are sufficient intent to start; `agent:ready` is not
  required.
- Publishing a newer plan revision invalidates the previous `agent:approved` AND stops
  the in-flight Coder with confirmation: the orchestrator requires the session to leave
  the active-execution registry (`GET /api/session/active`) and the client process to be
  actually dead before it announces the stop and moves to `plan_review`. An `interrupt`
  API error always means "not confirmed" (fail-safe), even if indirect evidence looks
  clean. If confirmation fails, the Issue goes to `agent:blocked` (reason `stop-failed`)
  with diagnostics — never to `plan_review` with a false "stopped" claim. `retry`
  re-confirms the stop and completes the interrupted transition to `plan_review`; it
  never blindly restarts the implementation. Nothing is ever auto-reverted.
- Technical barrier independent of prompt compliance: `pre-commit`/`pre-push` guards are
  installed into the worktree's git directory (`core.hooksPath` via per-worktree config).
  The guard queries GitHub live on every git operation and fails closed:
  * `approve` mode (initial implementation): requires a live `agent:approved` — removing
    the label blocks commit/push immediately even while `agent:implementing` remains;
  * `fix` mode (review-fix loop, where the approval was consumed at PR creation):
    authorization is the orchestrator's phase labels;
  * both modes: block when the maximum plan revision differs from the guard's revision
    (approval-to-revision binding), when `agent:plan-review` or `agent:blocked` is present,
    when `agent:implementing` is gone, or when GitHub is unreachable.
  Known limitation: the check and the git operation are not atomic (TOCTOU window of
  milliseconds; a revocation landing inside it is observed by the next guard run/watch,
  and nothing auto-merges) — deliberate, see PR #15 residual risks.
- Launching a new Issue requires a successful `git fetch origin`; on fetch failure the
  launch stops with `agent:blocked` (reason `git-fetch`) instead of silently basing the
  work on a possibly stale `origin/main`.
- At most `MAX_PARALLEL` (default 3) streams run; extra Issues stay queued, and `watch`
  advances the queue automatically when a slot frees (re-run `up` to add new Issues or
  to trigger progression immediately).
- Closing an Issue automatically sets `agent:done`.
- Dependencies are read from the `## Зависимости` section of the Issue body (`#NNN`
  references); open dependencies block implementation, not planning.

## Setup (once, after merge)

```bash
scripts/agents/setup-labels.sh   # creates exactly the agent:* label set, idempotently
```

Models and reasoning levels are never pinned in the project: choose per run
(`--architect-model`, `--coder-model`, `provider/model#variant`) or interactively.

## Commands

```bash
scripts/agents/orchestrate.sh up 13 14 15          # batch start (idempotent)
scripts/agents/orchestrate.sh up --ready           # start Issues labeled agent:ready
scripts/agents/orchestrate.sh attach               # tmux attach (control + issue windows)
scripts/agents/orchestrate.sh status               # states, labels, sessions, PRs, queue
scripts/agents/orchestrate.sh watch                # label/state synchronization loop
scripts/agents/orchestrate.sh replan N             # new plan revision via Architect
scripts/agents/orchestrate.sh retry N              # resume a blocked/failed stream
scripts/agents/orchestrate.sh doctor               # environment/integrity checks
scripts/agents/orchestrate.sh models               # available OpenCode models
scripts/agents/orchestrate.sh set-model N architect|coder provider/model[#variant]
```

Typical loop:

1. `up <numbers>` — creates worktree `../<repo>-worktrees/issue-<N>`, branch
   `feature/issue-<N>-<slug>`, session, tmux window with the Architect; sets
   `agent:planning`.
2. Architect publishes the plan; `watch` sets `agent:plan-review`.
3. Human reviews and sets `agent:approved` (this approval binds that revision).
4. `watch` switches the same session to the Coder and starts implementation;
   sets `agent:implementing`.
5. Coder opens the PR; `watch` sets `agent:pr-ready`.
6. Human/external reviewer sets review labels; merge is performed only by the human.
7. Issue closes → `agent:done`.

Recovery: after a terminal or WSL restart re-run `up` — worktrees, OpenCode sessions and
state persist; tmux windows are recreated and reattached; uncommitted changes remain.

## Boundaries

- The orchestrator and agents never merge; `agent:ready-to-merge` only signals the human.
- Planning never touches files; implementation never touches labels.
- Errors are isolated per Issue: one failed stream never stops the others.
- Never run destructive git commands or delete worktrees with changes.
