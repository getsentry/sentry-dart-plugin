import '../configuration.dart';

extension SentryCliArgs on Configuration {
  /// The `--log-level` value for Sentry CLI. v4 rejects `off`, so it gets
  /// `error`, its quietest level.
  String? get cliLogLevel =>
      logLevel?.toLowerCase() == 'off' ? 'error' : logLevel;

  List<String> logLevelArgs() => [
        if (cliLogLevel != null) ...['--log-level', cliLogLevel!],
      ];

  List<String> orgProjectArgs() => [
        if (org != null) ...['--org', org!],
        if (project != null) ...['--project', project!],
      ];

  /// Sentry CLI v4 has no `--url` or `--auth-token` flags, so the URL and
  /// token from the plugin config are passed through the environment.
  ///
  /// `SENTRY_HOST` wins over `SENTRY_URL` in the CLI, so both are set.
  /// `SENTRY_FORCE_ENV_TOKEN` makes the configured token win over a login
  /// stored by `sentry auth login`, as `--auth-token` did in v3.
  Map<String, String>? cliEnvironment() {
    final env = <String, String>{
      if (url != null) ...{'SENTRY_URL': url!, 'SENTRY_HOST': url!},
      if (authToken != null) ...{
        'SENTRY_AUTH_TOKEN': authToken!,
        'SENTRY_FORCE_ENV_TOKEN': '1',
      },
    };
    return env.isEmpty ? null : env;
  }
}
