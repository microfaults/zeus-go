@AGENTS.md

## Claude Code only

<!-- Keep this file to the import plus Claude-specific notes; repo knowledge belongs in AGENTS.md. Last verified 2026-11-16. -->
- In this repo the main checkout is the current tree (`develop`). Give subagents this checkout's absolute path.
- Auto memory under `~/.claude/projects/` is machine-local and keyed by the launch directory. It is not a substitute for `AGENTS.md`: put durable repo facts there.
