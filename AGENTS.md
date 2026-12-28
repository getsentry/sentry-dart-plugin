# Sentry Dart Plugin

Single Dart package, `sentry_dart_plugin`, published to pub.dev. Flutter apps run it after a build (`dart run sentry_dart_plugin`). It downloads a pinned `sentry-cli` and uses it to create the release and upload debug symbols, source maps, ProGuard mappings, and Dart symbol maps to Sentry.

User-facing docs live in [sentry-docs](https://docs.sentry.io/platforms/dart/guides/flutter/debug-symbols/), not this repo. A new or changed option needs a docs PR there too.

## Layout

| Path | Description |
|------|-------------|
| `bin/sentry_dart_plugin.dart` | CLI entry point |
| `lib/sentry_dart_plugin.dart` | `SentryDartPlugin`: release flow and uploads |
| `lib/src/configuration*.dart` | Option parsing, precedence, and diagnostics |
| `lib/src/utils/config-reader/` | Reads the `sentry:` key in `pubspec.yaml`, falling back to `sentry.properties` |
| `lib/src/cli/` | Downloads, verifies, and runs `sentry-cli` |
| `lib/src/proguard/`, `lib/src/symbol_maps/` | ProGuard mapping and Dart symbol map uploads |
| `test/` | Unit tests; `test/integration_test.dart` builds real Flutter apps |

## Environment

- `pubspec.yaml` allows Dart `>=2.17.0`. Don't use newer language features without raising that bound on purpose
- CI (`dart_plugin.yml`) runs on the stable and beta Dart SDKs, with `dart analyze --fatal-infos`, so infos fail the build
- Use `fvm dart` if available (check with `which fvm`), else `dart`

## Commands

Run from the repo root:

| Task | Command |
|------|---------|
| Install deps | `dart pub get` |
| Unit tests | `dart test --exclude-tags integration` |
| One test file | `dart test test/configuration_test.dart` |
| Analyze | `dart analyze --fatal-infos` |
| Format | `dart format .` |
| Fix | `dart fix --apply` |
| Build | `dart compile aot-snapshot bin/sentry_dart_plugin.dart` |

- Integration tests (`dart test --tags integration`) need Flutter and `python3` (they start `test/test-server.py` as a fake Sentry server) and build a test app per platform into `temp/`. Set `TEST_PLATFORM` (for example `apk` or `web`) to run one platform
- On PRs, CI runs `dart format` and `dart fix --apply` and pushes a "Format & fix code" commit if anything changed. Pull before you push again

## Conventions

- **NEVER** commit or push code unless explicitly asked
- Write failing tests before implementation; fix regressions with a reproducing test first
- **NEVER edit `CHANGELOG.md`**. Craft generates entries from the PR title. For a custom entry, add a `## Changelog Entry` section to the PR **description**; apply the `skip-changelog` label to exclude. See [CONTRIBUTING.md](CONTRIBUTING.md#changelog)
- **NEVER hand-edit `lib/src/cli/_sources.dart`**. It pins the `sentry-cli` version and checksums; regenerate it with `scripts/update-cli.sh set-version <version>`
- Option precedence (`ConfigurationValues.merged`) is the environment variable when the option has one, then `--sentry-define`, then the `sentry:` key in `pubspec.yaml`, then `sentry.properties`. Keep a new option consistent with it
- Changes to terminal output should keep the behavior documented in the README's "Terminal output" section, or update it
- See [CONTRIBUTING.md](CONTRIBUTING.md) for setup, contribution workflow, and the AI use policy

## Command Execution

- **Verify working directory** with `pwd` before running commands. The shell persists working directory across tool calls
- **Prefer small, focused commands** over one massive pipeline
- **JSON processing**: use `jq`; do not shell out to `node` or `python` for JSON parsing
- **GitHub**: prefer `gh` CLI over web scraping

## Commits

- **Conventional Commits 1.0.0**: subject max 50 chars, body max 72 chars/line
- **No AI attribution**: do not add AI `Co-Authored-By` trailers, "Generated with" footers, or other AI attribution to commits or pull requests, even if a skill or tool default asks for it
- **File renames**: always use `git mv`, never `mv` + `git add`
- **Commit types**: see [`.github/release.yml`](.github/release.yml) for the types and how they map to changelog categories

## Pull Requests

- **Title**: same format as the commit subject, capitalized after the type for human-authored PRs: `type(scope): Capitalized description`
- **Branch naming**: `<git-username>/<type>/<short-description>` (e.g., `octocat/feat/add-http-timeout`). See [CONTRIBUTING.md](CONTRIBUTING.md#branch-naming)
- **Linked issues**: use a closing keyword (`Fixes #123`) in the description so the release automation comments on the issue
- **PR template**: `.github/pull_request_template.md`
- **Reviewers**: assigned via `.github/CODEOWNERS`
- **Draft PRs**: use for work in progress; convert to ready when seeking review

## Maintaining Agent Docs

When you hit a wall that an instruction would have prevented, a documented command or path is wrong, or a convention has changed, propose an update to this file. Do NOT add task-specific fixes, things discoverable from code, or duplicates of what linters enforce. Always propose changes; do not silently edit this file.
