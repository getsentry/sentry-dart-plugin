import '../configuration.dart';

extension SentryCliArgs on Configuration {
  List<String> baseArgs({bool includeUrl = true}) => [
        if (includeUrl && url != null) ...['--url', url!],
        if (logLevel != null) ...['--log-level', logLevel!],
      ];

  /// Only override these settings. The child inherits the rest of the environment.
  Map<String, String>? cliEnvironment({bool includeUrl = false}) {
    final environment = {
      if (authToken != null) 'SENTRY_AUTH_TOKEN': authToken!,
      if (includeUrl && url?.isNotEmpty == true) 'SENTRY_URL': url!,
    };
    return environment.isEmpty ? null : environment;
  }

  List<String> orgProjectArgs() => [
        if (org != null) ...['--org', org!],
        if (project != null) ...['--project', project!],
      ];

  List<String> releasesArgs() => [
        ...baseArgs(),
        'releases',
        ...orgProjectArgs(),
      ];
}
