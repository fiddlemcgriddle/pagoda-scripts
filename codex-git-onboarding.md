# Codex + Git onboarding (quick practical guide)

## What this workspace is

- In this session, your repo is mounted at `/workspace/CSS-files`.
- Treat this as a checked-out git working tree that the coding agent can edit.
- Chat text is not source control; files committed with git are the durable history.

## Workflow to connect your normal repo practice

1. Clone your real repo locally (or use existing clone).
2. Ensure branch hygiene:
   - `git checkout -b feature/appbucket-suite`
3. Add/update files in repo (scripts, docs, tests).
4. Commit frequently with meaningful messages.
5. Push branch and open PR.

## Minimal git commands you should know

```bash
git status
git checkout -b feature/name
git add <files>
git commit -m "feat: add ..."
git pull --rebase origin main
git push -u origin feature/name
git log --oneline --decorate -n 20
git diff
git diff --staged
```

## Practical collaboration pattern with Codex

- Put the script in a real file path first (example: `scripts/New-AppBucketSuite.ps1`).
- Ask for concrete changes against file paths.
- Ask Codex to run checks, commit, and draft PR notes.
- Review diff, iterate, then merge PR.

## Good first habits

- Keep one purpose per commit.
- Prefer small PRs.
- Use `-WhatIf` in PowerShell scripts that modify files.
- Include docs/examples in the same commit as behavior changes.

## Example request template for future sessions

"Edit `scripts/New-AppBucketSuite.ps1` to support suite link-name overrides.
Run syntax checks, commit with a conventional message, and draft PR summary."
