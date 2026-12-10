#!/usr/bin/env bash
# 起假服务器，在 iPhone 与 iPad 模拟器上渲染界面截图，输出到 build/screenshots。
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
mkdir -p build/screenshots
project=(-project ViewArc.xcodeproj -scheme ViewArc -clonedSourcePackagesDirPath "$PWD/build/SourcePackages")

python3 scripts/demo-server.py 8096 > build/demo-server.log 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT

xcodebuild "${project[@]}" -onlyUsePackageVersionsFromResolvedFile -resolvePackageDependencies
destinations="$(xcrun simctl list devices available --json |
    xcrun swift scripts/select-simulator.swift "${VIEWARC_SIMULATOR_RUNTIME:-}" both)"

status=0
while IFS=$'\t' read -r family simulator_id; do
    printf 'Rendering %s screenshots\n' "$family"
    # 模拟器需要本地签名，钥匙串才能保存假账号。
    TEST_RUNNER_VIEWARC_SCREENSHOT_DIR="$PWD/build/screenshots" \
        xcodebuild "${project[@]}" -disableAutomaticPackageResolution -configuration Debug \
        -destination "platform=iOS Simulator,id=$simulator_id" -derivedDataPath "$PWD/build/DerivedData" \
        -only-testing:ViewArcTests/ScreenshotTests -parallel-testing-enabled NO \
        -IDEBuildingContinueBuildingAfterErrors=YES CODE_SIGN_IDENTITY=- test \
        </dev/null || status=$?
done <<< "$destinations"

ls -l build/screenshots
exit "$status"
