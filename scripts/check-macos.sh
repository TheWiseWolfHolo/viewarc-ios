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
xcrun swift test --package-path Packages/ViewArcCore

derived_data="$PWD/build/DerivedData"
if [[ -z "${VIEWARC_TEST_DESTINATION:-}" ]]; then
    simulator_id="$(xcrun simctl list devices available --json | xcrun swift scripts/select-simulator.swift)"
    VIEWARC_TEST_DESTINATION="platform=iOS Simulator,id=$simulator_id"
fi

mkdir -p build
result_bundle="$PWD/build/ViewArc-$(date -u +%Y%m%dT%H%M%SZ)-$$.xcresult"
xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -configuration Debug \
    -destination "$VIEWARC_TEST_DESTINATION" -derivedDataPath "$derived_data" \
    -resultBundlePath "$result_bundle" -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test

xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$derived_data" \
    CODE_SIGNING_ALLOWED=NO build
