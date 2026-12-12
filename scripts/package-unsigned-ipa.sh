#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
check_source() {
    [[ -n "${IPA_SOURCE_COMMIT:-}" ]] || return 0
    local head changes
    head="$(git rev-parse --verify HEAD)"
    if [[ "$head" != "$IPA_SOURCE_COMMIT" ]]; then
        echo "error: expected commit $IPA_SOURCE_COMMIT, checked out $head" >&2
        exit 1
    fi
    changes="$(git status --porcelain --untracked-files=normal)"
    if [[ -n "$changes" ]]; then
        echo 'error: pinned IPA builds require a clean checkout' >&2
        printf '%s\n' "$changes" >&2
        exit 1
    fi
}

check_source
if [[ "$(uname -s)" != Darwin ]]; then
    printf '%s\n' 'The Xcode build requires macOS.' >&2
    exit 1
fi

xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
xcrun --sdk iphoneos metal --version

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

expected_version="$(awk '$1 == "MARKETING_VERSION" {print $3}' Config/App.xcconfig)"
expected_build="$(awk '$1 == "CURRENT_PROJECT_VERSION" {print $3}' Config/App.xcconfig)"
if [[ ! "$version" =~ ^[0-9]+([.][0-9]+)*$ || ! "$build" =~ ^[0-9]+([.][0-9]+)*$ ||
      "$version" != "$expected_version" || "$build" != "$expected_build" ||
      "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" != app.viewarc.ios ]]; then
    printf '%s\n' 'The app identifier, version or build does not match the project.' >&2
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
unzip -tq "$staging/package.ipa"
check_source
[[ ! -d "$output" ]] || { echo "error: output is a directory: $output" >&2; exit 1; }
bytes="$(stat -f %z "$staging/package.ipa")"
digest="$(shasum -a 256 < "$staging/package.ipa")"
mv -f "$staging/package.ipa" "$output"
printf 'source_commit=%s version=%s build=%s bytes=%s sha256=%s\n' \
    "${IPA_SOURCE_COMMIT:-unverified}" "$version" "$build" "$bytes" "${digest%% *}"
printf '%s\n' "$output"
