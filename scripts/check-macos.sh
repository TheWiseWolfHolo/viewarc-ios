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

package_lock="$PWD/ViewArc.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
read_mpvkit_revision() {
    /usr/bin/plutil -extract pins.0.state.revision raw -o - "$package_lock"
}
if [[ "$(/usr/bin/plutil -extract pins.0.identity raw -o - "$package_lock")" != mpvkit ]]; then
    printf '%s\n' 'The shared SwiftPM lock must include the pinned MPVKit dependency.' >&2
    exit 1
fi
pinned_mpvkit_revision="$(read_mpvkit_revision)"
xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -resolvePackageDependencies
if [[ "$(read_mpvkit_revision)" != "$pinned_mpvkit_revision" ]]; then
    printf '%s\n' 'SwiftPM resolved a different MPVKit revision. Verify the package lock before building.' >&2
    exit 1
fi

derived_data="$PWD/build/DerivedData"
mkdir -p build
run_id="$(date -u +%Y%m%dT%H%M%SZ)-$$"
test_exit_status=0
xcrun swift test --package-path Packages/ViewArcCore || test_exit_status=$?

test_simulator() {
    local label="$1" destination="$2"
    printf 'Testing %s (%s)\n' "$label" "$destination"
    xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -configuration Debug \
        -disableAutomaticPackageResolution \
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
    -disableAutomaticPackageResolution \
    -destination 'generic/platform=iOS' -derivedDataPath "$derived_data" \
    CODE_SIGNING_ALLOWED=NO build
xcrun lipo -verify_arch arm64 "$derived_data/Build/Products/Release-iphoneos/ViewArc.app/ViewArc"
exit "$test_exit_status"
