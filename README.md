# Sentry Dart Plugin

[![Sentry Dart Plugin](https://github.com/getsentry/sentry-dart-plugin/actions/workflows/dart_plugin.yml/badge.svg)](https://github.com/getsentry/sentry-dart-plugin/actions/workflows/dart_plugin.yml)
[![pub package](https://img.shields.io/pub/v/sentry_dart_plugin.svg)](https://pub.dev/packages/sentry_dart_plugin)
[![pub points](https://img.shields.io/pub/points/sentry_dart_plugin)](https://pub.dev/packages/sentry_dart_plugin/score)

A Dart Build Plugin that uploads debug symbols for Android, iOS/macOS and source maps for Web to Sentry via [Sentry CLI](https://cli.sentry.dev).

## Installation and Usage

Please refer to [Sentry Dart Plugin's documentation page](https://docs.sentry.io/platforms/dart/guides/flutter/debug-symbols/).

### Flutter WebAssembly

Build with `flutter build web --wasm --source-maps` and run `dart run sentry_dart_plugin` with `upload_source_maps: true` before deployment. Deploy the updated `main.dart.wasm` and `main.dart.mjs` together. The plugin registers the Wasm build ID in the loader so the SDK can match stack frames to the uploaded map.

Use the bundled Sentry CLI or version 4.9.0 or later. For function names, add `--no-strip-wasm` to the build command. Stripped builds still provide file names and line numbers.

## Command-line options

Run `dart run sentry_dart_plugin --help` to list the options and configuration keys, or `--version` to print the plugin version. Neither needs a configured project or network access.

Set any configuration key on the command line with `--sentry-define=<key>=<value>`, for example `--sentry-define=upload_source_maps=true`. Command-line values override the `sentry:` block in `pubspec.yaml` and `sentry.properties`.

The plugin exits with code 2, before reading any configuration, for an unknown argument, a define without `=<value>`, or a `true`/`false` setting with another value. Unknown keys in `--sentry-define`, the `sentry:` block, or `sentry.properties` produce a warning with the closest known key, and the run continues. Dotted keys in `sentry.properties`, such as `defaults.org`, belong to sentry-cli and are not checked.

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

A failed optional Dart obfuscation-map upload is reported on stderr and counted in the final release status. A fatal sentry-cli failure returns the child's exit code. When an operation fails, stderr includes the cause reported by sentry-cli when available. At lower verbosity, the plugin prints one reminder to rerun with `SENTRY_LOG_LEVEL=debug`.
