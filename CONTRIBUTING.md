# Contributing

- Keep modules focused; UI code lives in `TetherApp`, logic in the kits.
- Add tests for parsers and protocol code (`make test`).
- Never commit real host names, user names or paths — use `example.com` and `user` in tests and docs.
- Run `make build` with no warnings before opening a pull request.
- New menu commands get their shortcut from `Sources/TetherApp/App/Shortcuts.swift`, so the Keyboard Shortcuts window stays complete. Keep ⌘ for the app; never take a key without ⌘ away from the terminal.
- Write everything (UI text, code, comments, commits) in English.
- Do **not** bump `VERSION`, `Sources/TetherCore/AppInfo.swift`, the version line in `README.md`, or add/edit files under `release-notes/` in pull requests — versions and release notes are managed by the maintainer when cutting a release.
- Run `make privacy` and `make test` before opening a pull request. Project rules are in `CLAUDE.md`.
