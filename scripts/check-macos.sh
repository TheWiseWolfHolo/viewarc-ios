#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [[ "$(uname -s)" != Darwin ]]; then
    printf '%s\n' 'The Xcode build requires macOS.' >&2
    exit 1
fi

xcodebuild -version
xcrun swift --version
xcodebuild -showsdks
xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -resolvePackageDependencies

derived_data="$PWD/build/DerivedData"
mkdir -p build
run_id="$(date -u +%Y%m%dT%H%M%SZ)-$$"
test_exit_status=0
xcrun swift test --package-path Packages/ViewArcCore || test_exit_status=$?

test_simulator() {
    local label="$1" destination="$2"
    printf 'Testing %s (%s)\n' "$label" "$destination"
    xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -configuration Debug \
        -destination "$destination" -derivedDataPath "$derived_data" \
        -resultBundlePath "$PWD/build/ViewArc-$label-$run_id.xcresult" \
        -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
}

if [[ -n "${VIEWARC_TEST_DESTINATION:-}" ]]; then
    test_simulator explicit "$VIEWARC_TEST_DESTINATION" || test_exit_status=$?
elif destinations="$(xcrun simctl list devices available --json | \
        xcrun swift scripts/select-simulator.swift "${VIEWARC_SIMULATOR_RUNTIME:-}")"; then
    while IFS=$'\t' read -r family simulator_id; do
        test_simulator "$family" "platform=iOS Simulator,id=$simulator_id" || test_exit_status=$?
    done <<< "$destinations"
else
    test_exit_status=$?
fi

xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$derived_data" \
    CODE_SIGNING_ALLOWED=NO build
exit "$test_exit_status"
