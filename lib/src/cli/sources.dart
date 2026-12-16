class CLISource {
  final String name;
  final String version;

  /// SHA-256 of the binary.
  final String hash;

  /// SHA-256 of the gzipped binary (`<name>.gz`), which is what the plugin
  /// downloads.
  final String archiveHash;

  CLISource(this.name, this.version, this.hash, this.archiveHash);

  /// URL of the binary.
  Uri formatDownloadUrl(String prefix, String? versionOverride) =>
      _formatUrl(prefix, versionOverride, name);

  /// URL of the gzipped binary, about a quarter of the binary's size.
  Uri formatArchiveUrl(String prefix, String? versionOverride) =>
      _formatUrl(prefix, versionOverride, '$name.gz');

  Uri _formatUrl(String prefix, String? versionOverride, String fileName) {
    if (prefix.endsWith('/')) {
      prefix = prefix.substring(0, prefix.length - 1);
    }

    final parsed = Uri.parse(prefix);
    return parsed.replace(
      pathSegments: [
        ...parsed.pathSegments,
        versionOverride ?? version,
        fileName
      ],
    );
  }
}

// TODO after increasing min dart SDK version to 2.13.0
// typedef CLISources = Map<HostPlatform, CLISource>;
