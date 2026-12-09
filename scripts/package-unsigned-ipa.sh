#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [[ "$(uname -s)" != Darwin ]]; then
    printf '%s\n' 'The Xcode build requires macOS.' >&2
    exit 1
fi

mkdir -p build
root="$PWD"
clones="$root/build/SourcePackages"
derived_data="$root/build/DerivedData"
lock="$root/ViewArc.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
commit="$(git rev-parse --short HEAD)"
revision="$(python3 -c '
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
matches = [p["state"]["revision"] for p in data.get("pins", []) if str(p.get("identity", "")).lower() == "mpvkit"]
if len(matches) != 1:
    sys.exit(1)
print(matches[0])
' "$lock")"
if [[ "$revision" != 288527dffbc6d3e63cce147fc7b520c64a791603 ]]; then
    printf '%s\n' 'The shared MPVKit revision differs from the repository pin.' >&2
    exit 1
fi

project=(-project ViewArc.xcodeproj -scheme ViewArc -clonedSourcePackagesDirPath "$clones")
xcodebuild "${project[@]}" -onlyUsePackageVersionsFromResolvedFile -resolvePackageDependencies
if [[ "$(git -C "$clones/checkouts/MPVKit" rev-parse HEAD)" != "$revision" ]]; then
    printf '%s\n' 'The resolved MPVKit checkout differs from Package.resolved.' >&2
    exit 1
fi

xcodebuild "${project[@]}" -disableAutomaticPackageResolution -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$derived_data" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= VIEWARC_GIT_SHA="$commit" build

app="$derived_data/Build/Products/Release-iphoneos/ViewArc.app"
plist="$app/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")"
executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")"

if [[ ! "$version" =~ ^[0-9]+([.][0-9]+)*$ || ! "$build" =~ ^[0-9]+([.][0-9]+)*$ ]]; then
    printf '%s\n' 'The expected app and build versions are missing.' >&2
    exit 1
fi
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :ViewArcGitCommit' "$plist")" != "$commit" ||
      "$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$plist")" != 18.0 ||
      "$(/usr/libexec/PlistBuddy -c 'Print :UIDeviceFamily:0' "$plist")" != 1 ||
      "$(/usr/libexec/PlistBuddy -c 'Print :UIDeviceFamily:1' "$plist")" != 2 ||
      "$(xcrun lipo -archs "$app/$executable")" != arm64 ]] ||
      /usr/libexec/PlistBuddy -c 'Print :UIDeviceFamily:2' "$plist" >/dev/null 2>&1; then
    printf '%s\n' 'The commit, deployment version, device families or executable architecture do not match.' >&2
    exit 1
fi
if [[ ! -f "$app/PanoramaGPU.glsl" || ! -f "$app/default.metallib" || ! -f "$app/PrivacyInfo.xcprivacy" ||
      -e "$app/_CodeSignature" || -e "$app/embedded.mobileprovision" ]]; then
    printf '%s\n' 'A required shader or privacy manifest is missing, or the app contains signing data.' >&2
    exit 1
fi

staging="$(mktemp -d "$root/build/.viewarc-ipa.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
mkdir "$staging/Payload"
ditto "$app" "$staging/Payload/ViewArc.app"
ditto -c -k --keepParent "$staging/Payload" "$staging/package.ipa"
output="$root/build/ViewArc-${version}-b${build}-${commit}-unsigned.ipa"
mv "$staging/package.ipa" "$output"
printf '%s\n' "$output"
