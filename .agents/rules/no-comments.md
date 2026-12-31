---
trigger: always_on
---

# Zero-Comment Codebase Rule

- All source, script, configuration, and localization files (`.swift`, `.c`, `.h`, `.js`, `.mjs`, `.sh`, `.yml`, `.strings`, `.py`) MUST contain zero comments (`//`, `///`, `/* ... */`, `# ...`), including documentation comments and `// MARK:` markers.
- Keep code self-explanatory through precise naming, shallow control flow, and small cohesive modules.
- Only two compiler or operating-system header tokens are exempt:
  1. Line 1 `// swift-tools-version: <version>` in `Package.swift`.
  2. Line 1 `#!...` shebangs in executable scripts (`.sh`, `.mjs`, `.py`).
- Before finishing any change, run `python3 scripts/enforce_no_comments.py --check` from the repository root and verify it exits with status `0` and zero violations.
