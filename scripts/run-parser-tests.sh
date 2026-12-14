#!/bin/bash
set -euo pipefail

# Compile the actual provider sources, not copies or parser mocks. This CLI
# XCTest runner never launches/re-registers the user's menu-bar app.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_ROOT="${CLAUDE_STATISTICS_SDK:-${REPO_ROOT}/../xcframework/ClaudeStatisticsKit.xcframework/macos-arm64_x86_64}"
if [ ! -d "${SDK_ROOT}/ClaudeStatisticsKit.framework" ]; then
    echo "Build the host SDK with scripts/build-xcframework.sh first, or set CLAUDE_STATISTICS_SDK." >&2
    exit 2
fi
TEST_BUILD="$(mktemp -d /tmp/claude-plugin-tests.XXXXXX)"
PLATFORM_ROOT="$(xcrun --sdk macosx --show-sdk-platform-path)"
echo "==> Building provider parser tests in ${TEST_BUILD}"
xcrun swiftc -O -g -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
    -F "${SDK_ROOT}" -F "${PLATFORM_ROOT}/Developer/Library/Frameworks" \
    -I "${PLATFORM_ROOT}/Developer/usr/lib" -L "${PLATFORM_ROOT}/Developer/usr/lib" \
    -framework ClaudeStatisticsKit -framework XCTest \
    -Xlinker -rpath -Xlinker "${SDK_ROOT}" \
    -Xlinker -rpath -Xlinker "${PLATFORM_ROOT}/Developer/Library/Frameworks" \
    -Xlinker -rpath -Xlinker "${PLATFORM_ROOT}/Developer/usr/lib" \
    "${REPO_ROOT}"/Sources/AntigravityPlugin/*.swift \
    "${REPO_ROOT}"/Sources/GeminiPlugin/*.swift \
    "${REPO_ROOT}"/Sources/CodexPlugin/*.swift \
    "${REPO_ROOT}"/Tests/*.swift -o "${TEST_BUILD}/ProviderParserTests"
"${TEST_BUILD}/ProviderParserTests"
