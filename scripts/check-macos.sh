#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [[ "$(uname -s)" != Darwin ]]; then
    printf '%s\n' 'The Xcode build requires macOS.' >&2
    exit 1
fi

families=phone
if [[ "${1:-}" == --both-families ]]; then
    families=both
    shift
fi
if [[ $# -gt 0 ]]; then
    printf '%s\n' 'Usage: bash scripts/check-macos.sh [--both-families]' >&2
    exit 2
fi

mkdir -p build
clones="$PWD/build/SourcePackages"
derived_data="$PWD/build/DerivedData"
lock="$PWD/ViewArc.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
revision="$(python3 -c '
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
matches = [p["state"]["revision"] for p in data.get("pins", []) if str(p.get("identity", "")).lower() == "mpvkit"]
if len(matches) != 1:
    sys.exit(1)
print(matches[0])
' "$lock")"
project=(-project ViewArc.xcodeproj -scheme ViewArc -clonedSourcePackagesDirPath "$clones")
xcodebuild -version
xcrun swift --version
xcodebuild -showsdks
xcodebuild "${project[@]}" -onlyUsePackageVersionsFromResolvedFile -resolvePackageDependencies
if [[ "$(git -C "$clones/checkouts/MPVKit" rev-parse HEAD)" != "$revision" ]]; then
    printf '%s\n' 'The resolved MPVKit checkout differs from Package.resolved.' >&2
    exit 1
fi

run_id="$(date -u +%Y%m%dT%H%M%SZ)-$$"
test_exit_status=0
xcrun swift test --package-path Packages/ViewArcCore || test_exit_status=$?

test_simulator() {
    local label="$1" destination="$2"
    printf 'Testing %s (%s)\n' "$label" "$destination"
    xcodebuild "${project[@]}" -disableAutomaticPackageResolution -configuration Debug \
        -destination "$destination" -derivedDataPath "$derived_data" \
        -resultBundlePath "$PWD/build/ViewArc-$label-$run_id.xcresult" \
        -parallel-testing-enabled NO -IDEBuildingContinueBuildingAfterErrors=YES CODE_SIGNING_ALLOWED=NO test
}

if [[ -n "${VIEWARC_TEST_DESTINATION:-}" ]]; then
    test_simulator explicit "$VIEWARC_TEST_DESTINATION" || test_exit_status=$?
elif destinations="$(xcrun simctl list devices available --json | \
        xcrun swift scripts/select-simulator.swift "${VIEWARC_SIMULATOR_RUNTIME:-}" "$families")"; then
    while IFS=$'\t' read -r family simulator_id; do
        test_simulator "$family" "platform=iOS Simulator,id=$simulator_id" || test_exit_status=$?
    done <<< "$destinations"
else
    test_exit_status=$?
fi

xcodebuild "${project[@]}" -disableAutomaticPackageResolution -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$derived_data" \
    CODE_SIGNING_ALLOWED=NO build
if [[ "$(xcrun lipo -archs "$derived_data/Build/Products/Release-iphoneos/ViewArc.app/ViewArc")" != arm64 ]]; then
    printf '%s\n' 'The device executable is expected to be arm64.' >&2
    exit 1
fi
exit "$test_exit_status"
