# Sentry Dart Plugin

[![Sentry Dart Plugin](https://github.com/getsentry/sentry-dart-plugin/actions/workflows/dart_plugin.yml/badge.svg)](https://github.com/getsentry/sentry-dart-plugin/actions/workflows/dart_plugin.yml)
[![pub package](https://img.shields.io/pub/v/sentry_dart_plugin.svg)](https://pub.dev/packages/sentry_dart_plugin)
[![pub points](https://img.shields.io/pub/points/sentry_dart_plugin)](https://pub.dev/packages/sentry_dart_plugin/score)

A Dart Build Plugin that uploads debug symbols for Android, iOS/macOS and source maps for Web to Sentry via [sentry-cli](https://docs.sentry.io/product/cli/).

## Installation and Usage

Please refer to [Sentry Dart Plugin's documentation page](https://docs.sentry.io/platforms/dart/guides/flutter/debug-symbols/).

## Terminal output

By default the plugin prints the release, artifact upload outcomes, and final release status to stdout. Upload summaries distinguish newly uploaded files from files already on the server when sentry-cli provides that detail. Warnings and failures go to stderr. Redirected output uses plain lines, so the same messages work in CI.

A repeat web upload produces this summary:

```text
Sentry release demo@1.2.0 (my-org/my-project)
Web source maps (build/web): already on the server.
Release finalized: demo@1.2.0
```

Check the artifact line to see what reached Sentry. The release can still finalize when an upload is skipped or an optional upload fails.

| `log_level` | Output |
| --- | --- |
| Unset | Release and artifact results, warnings, and failures |
| `error` | Release and artifact results, and failed operations, including best-effort uploads |
| `warn` | Release and artifact results, errors, and warnings, including requested uploads skipped for missing inputs |
| `info` | Default output plus configuration overrides and skipped optional steps |
| `debug` | Resolved settings with their sources, sanitized commands, and detailed sentry-cli diagnostics |
| `trace` | Debug output plus sentry-cli trace diagnostics |

Set `SENTRY_LOG_LEVEL` in CI or pass `--sentry-define=log_level=debug` to the plugin. The environment takes precedence over command-line and file configuration. With no explicit level, sentry-cli keeps its own default.

With the default `commits: auto`, a failure to associate commits is a warning and the release still finalizes. This usually happens when the previous release's commit isn't in the local git history, as in shallow CI clones. Use a full clone, set `ignore_missing: true` to associate the most recent commits instead, or set `commits: false` to turn commit association off. If you set `commits` to a specific commit, such as `my-repo@abc123`, a failure is fatal.

A failed optional Dart obfuscation-map upload is reported on stderr and counted in the final release status. A fatal sentry-cli failure returns the child's exit code. When an operation fails, stderr includes the cause reported by sentry-cli when available. At lower verbosity, the plugin prints one reminder to rerun with `SENTRY_LOG_LEVEL=debug`.
