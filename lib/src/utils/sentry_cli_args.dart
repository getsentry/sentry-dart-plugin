import '../configuration.dart';

extension SentryCliArgs on Configuration {
  List<String> baseArgs({bool includeUrl = true}) => [
        if (includeUrl && url != null) ...['--url', url!],
        if (!authTokenFromEnvironment && authToken != null) ...[
          '--auth-token',
          authToken!,
        ],
        if (logLevel != null) ...['--log-level', logLevel!],
      ];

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
