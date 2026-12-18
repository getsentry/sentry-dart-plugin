/// The identity of a compiled Android or iOS app, as sentry_flutter's
/// `LoadReleaseIntegration` reads it at runtime through package_info_plus.
class AppMetadata {
  /// Uses [packageName] (the Android application ID or iOS bundle
  /// identifier), or [appName] when it is empty, as the SDK does.
  factory AppMetadata({
    required String? packageName,
    String? appName,
    required String? version,
    required String? buildNumber,
  }) {
    var name = _clean(packageName ?? '');
    if (name.isEmpty) name = _clean(appName ?? '');
    if (name.isEmpty) {
      throw const FormatException('no application ID or bundle identifier');
    }
    return AppMetadata._(
        name, _clean(version ?? ''), _clean(buildNumber ?? ''));
  }

  AppMetadata._(this.name, this.version, this.buildNumber);

  final String name;
  final String version;
  final String buildNumber;

  /// `name@version+buildNumber`, leaving out the parts that are empty.
  String get release {
    var release = name;
    if (version.isNotEmpty) release = '$release@$version';
    if (buildNumber.isNotEmpty) release = '$release+$buildNumber';
    return release;
  }

  String? get dist => buildNumber.isEmpty ? null : buildNumber;

  /// Replaces characters that a release can't contain, matching the SDK.
  static String _clean(String value) => value
      .replaceAll('/', '_')
      .replaceAll('\\', '_')
      .replaceAll('\t', '_')
      .replaceAll('\r\n', '_')
      .replaceAll('\r', '_')
      .replaceAll('\n', '_')
      .replaceAll('\u{0000}', '');
}
