@AGENTS.md

## Claude Code only

<!-- Keep this file to the import plus Claude-specific notes; repo knowledge belongs in AGENTS.md. Last verified 2026-11-16. -->
- In this repo the main checkout is the current tree (`develop`). Worktrees of zeus under `faults-lab/worktrees/` (`zeus-meta`, `zeus-refactor`) hold side branches, no newer than `develop`; a subagent started there loads their instructions, not these. Give subagents this checkout's absolute path.
- Auto memory under `~/.claude/projects/` is machine-local and keyed by the launch directory. It is not a substitute for `AGENTS.md`: put durable repo facts there.
