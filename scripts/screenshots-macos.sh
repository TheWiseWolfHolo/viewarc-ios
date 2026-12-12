#!/usr/bin/env bash
# 起假服务器，在 iPhone 与 iPad 模拟器上渲染界面截图，输出到 build/screenshots。
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
mkdir -p build/screenshots
project=(-project ViewArc.xcodeproj -scheme ViewArc -clonedSourcePackagesDirPath "$PWD/build/SourcePackages")

sample_dir="$(mktemp -d "$PWD/build/.vr-sample.XXXXXX")"
python3 scripts/demo-server.py 8096 "$sample_dir/vr.mp4" > build/demo-server.log 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true; rm -f "$sample_dir/vr.mp4"; rmdir "$sample_dir"' EXIT

xcodebuild "${project[@]}" -onlyUsePackageVersionsFromResolvedFile -resolvePackageDependencies
destinations="$(xcrun simctl list devices available --json |
    xcrun swift scripts/select-simulator.swift "${VIEWARC_SIMULATOR_RUNTIME:-}" both)"

status=0
while IFS=$'\t' read -r family simulator_id; do
    printf 'Rendering %s screenshots\n' "$family"
    # 保留 Debug 测试入口，按设备版优化 SwiftUI，避免调试用的隐式 AnyView 掩盖栈溢出。
    TEST_RUNNER_VIEWARC_SCREENSHOT_DIR="$PWD/build/screenshots" \
    TEST_RUNNER_VIEWARC_DEMO_VIDEO="$sample_dir/vr.mp4" \
        xcodebuild "${project[@]}" -disableAutomaticPackageResolution -configuration Debug \
        SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule SWIFT_ENABLE_OPAQUE_TYPE_ERASURE=NO \
        -destination "platform=iOS Simulator,id=$simulator_id" -derivedDataPath "$PWD/build/DerivedData" \
        -only-testing:ViewArcTests/ScreenshotTests -parallel-testing-enabled NO \
        -IDEBuildingContinueBuildingAfterErrors=YES CODE_SIGN_IDENTITY=- test \
        </dev/null || status=$?
done <<< "$destinations"

ls -l build/screenshots
exit "$status"
