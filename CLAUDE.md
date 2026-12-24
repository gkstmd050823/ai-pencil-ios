# AI-pencil (iOS / iPadOS)

## Scope
- Independent git repository (`ai-pencil-ios.git`) for the Swift iPadOS app (`AIPencil/`, `AIPencilUITests/`, `project.yml`).
- Do not touch parent Android files (`../app/`).

## Build & Verification
- No local Xcode/`swiftc` on this Windows machine: double-check every Swift edit for exact types, imports, `@MainActor`/`Sendable` isolation, optionality, and call sites before finishing.
- Local simulation check: `python tools/page_moves_sim.py` and `python -m py_compile` on any edited `tools/*.py`.
- Remote macOS build & IPA packaging run via GitHub Actions (`.github/workflows/build.yml` on `macos-26`); the orchestrator handles `git push`, `gh run watch`, and downloading `AIPencil-ipa` to `../dist/AIPencil-ipad-<MARKETING_VERSION>.ipa`.

## Worker Rules
- Put temporary scratch files only in `build/tmp/` and list them at the end.
- Do not run `git commit`, `git push`, or `gh workflow run`.
