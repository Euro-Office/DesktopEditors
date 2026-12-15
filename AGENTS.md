# DesktopEditors

Guidance for AI agents working in the DesktopEditors superproject. `CLAUDE.md` points here.

This repo pins the Euro-Office desktop editors' components as submodules (`core`, `desktop-sdk`, `desktop-apps`, `sdkjs`, `web-apps` and others) and holds the CI that builds the packages (`.github/workflows/build.yml`). Code changes go in the submodules; read a submodule's own `AGENTS.md`, where it has one (`sdkjs`), before working in it.

## Skills

Skills live in `.claude/skills/<name>/SKILL.md`. Claude Code loads them on its own; other agents can read the file and follow it.

- [ci-test-build](.claude/skills/ci-test-build/SKILL.md): build exactly the submodule commits checked out here on GitHub CI and download the packages, without opening a pull request.
