#!/bin/bash
# Set the version for the next published release and raise the build number by one.
# Usage: ./script/set-version.sh 0.2.0-beta.1   (beta/rc labels go to the beta channel)
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:?Usage: $0 <version, e.g. 0.2.0 or 0.2.0-beta.1>}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-(beta|rc)\.[0-9]+)?$ ]] || { echo "Version must look like 0.2.0, 0.2.0-beta.1, or 0.2.0-rc.1" >&2; exit 2; }
BUILD=$(( $(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' Info.plist) + 1 ))
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $VERSION" -c "Set CFBundleVersion $BUILD" Info.plist
echo "Version $VERSION, build $BUILD"
