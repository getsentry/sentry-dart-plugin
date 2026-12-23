#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
cd $SCRIPT_DIR/..

OLD_VERSION="${1}"
NEW_VERSION="${2}"

echo "Current version: ${OLD_VERSION}"
echo "Bumping version: ${NEW_VERSION}"

# Bump version in pubspec.yaml
perl -pi -e "s/^version: .*/version: $NEW_VERSION/" pubspec.yaml

# Bump the version the plugin reports with --version
perl -pi -e "s/^const pluginVersion = .*/const pluginVersion = '$NEW_VERSION';/" lib/src/version.dart
