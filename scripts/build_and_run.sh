#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# 工程文件保留源码仓库名称；Target、共享 Scheme、可执行文件统一使用 QuotioPlus。
TARGET_NAME="QuotioPlus"
PROJECT_FILE="${PROJECT_DIR}/Quotio.xcodeproj"
BUILD_DIR="${PROJECT_DIR}/build"
DERIVED_DATA="${BUILD_DIR}/DebugDerivedData"
CACHE_OWNER_FILE="${DERIVED_DATA}/.project-path"
APP_PATH="${DERIVED_DATA}/Build/Products/Debug/${TARGET_NAME}.app"
APP_BINARY="${APP_PATH}/Contents/MacOS/${TARGET_NAME}"
# 实际日志子系统跟随构建后的 Bundle ID，不固定为旧应用身份。
BUNDLE_ID="com.app.george.quotioplus"
MODE="run"

usage() {
    echo "Usage: $0 [--debug|--logs|--telemetry|--verify]"
    echo ""
    echo "Build the Debug app, stop only this checkout's previous Debug instance, and launch the fresh build."
    echo "  --debug      launch the app binary under lldb"
    echo "  --logs       launch and stream logs for the app process"
    echo "  --telemetry  launch and stream logs for subsystem ${BUNDLE_ID}"
    echo "  --verify     launch and confirm the process is running"
}

case "${1:-}" in
    "") ;;
    --debug|debug) MODE="debug" ;;
    --logs|logs) MODE="logs" ;;
    --telemetry|telemetry) MODE="telemetry" ;;
    --verify|verify) MODE="verify" ;;
    -h|--help)
        usage
        exit 0
        ;;
    *)
        usage >&2
        exit 1
        ;;
esac

mkdir -p "${BUILD_DIR}"

if [ -d "${DERIVED_DATA}" ] && {
    [ ! -f "${CACHE_OWNER_FILE}" ] || [ "$(cat "${CACHE_OWNER_FILE}")" != "${PROJECT_DIR}" ]
}; then
    echo "==> Resetting DerivedData from another checkout"
    rm -rf "${DERIVED_DATA}"
fi

mkdir -p "${DERIVED_DATA}"
printf '%s\n' "${PROJECT_DIR}" > "${CACHE_OWNER_FILE}"

echo "==> Building ${TARGET_NAME} (Debug)"
xcodebuild \
    -project "${PROJECT_FILE}" \
    -scheme "${TARGET_NAME}" \
    -configuration Debug \
    -destination "platform=macOS" \
    -derivedDataPath "${DERIVED_DATA}" \
    build \
    2>&1 | tee "${BUILD_DIR}/debug-build.log"

if [ ! -d "${APP_PATH}" ]; then
    echo "error: built app not found at ${APP_PATH}" >&2
    exit 1
fi

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${APP_PATH}/Contents/Info.plist")"

# 正式版与调试版可能共用进程名和 Bundle ID。只允许控制当前仓库实际构建出的二进制。
debug_app_instance() {
    /usr/bin/xcrun swift "${PROJECT_DIR}/scripts/debug_app_instance.swift" "$1" "${BUNDLE_ID}" "${APP_BINARY}"
}

echo "==> Checking this checkout's Debug instance"
debug_app_instance stop

case "${MODE}" in
    run)
        /usr/bin/open -n "${APP_PATH}"
        ;;
    debug)
        echo "==> Launching under lldb; type 'run' to start"
        exec lldb -- "${APP_BINARY}"
        ;;
    logs)
        /usr/bin/open -n "${APP_PATH}"
        echo "==> Streaming process logs; press Ctrl-C to stop"
        exec /usr/bin/log stream --style compact --predicate "process == \"${TARGET_NAME}\""
        ;;
    telemetry)
        /usr/bin/open -n "${APP_PATH}"
        echo "==> Streaming ${BUNDLE_ID} logs; press Ctrl-C to stop"
        exec /usr/bin/log stream --style compact --predicate "subsystem == \"${BUNDLE_ID}\""
        ;;
    verify)
        /usr/bin/open -n "${APP_PATH}"
        debug_app_instance verify
        echo "==> ${TARGET_NAME} is running"
        ;;
esac

echo "==> App: ${APP_PATH}"
echo "==> Build log: ${BUILD_DIR}/debug-build.log"
