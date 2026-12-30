import 'package:sentry_dart_plugin/sentry_dart_plugin.dart';
import 'package:sentry_dart_plugin/src/configuration.dart';
import 'package:sentry_dart_plugin/src/utils/injector.dart';

/// Keep the developer's or CI runner's Sentry settings out of mock CLI calls.
SentryDartPlugin createTestPlugin() {
  final plugin = SentryDartPlugin();
  injector.registerSingleton<Configuration>(
      () => Configuration(environment: const {}),
      override: true);
  return plugin;
}
