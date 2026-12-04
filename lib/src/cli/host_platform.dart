enum HostPlatform {
  darwinArm64,
  darwinX64,
  linuxArm64,
  linuxX64,
  windowsArm64,
  windowsX64,
}

extension HostPlatformUtils on HostPlatform {
  String get executableExtension =>
      (this == HostPlatform.windowsArm64 || this == HostPlatform.windowsX64)
          ? '.exe'
          : '';
}
