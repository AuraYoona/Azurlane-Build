#!/bin/bash
# 合并后的构建脚本，支持APK和XAPK格式
# 公共变量参数 部分从Github Action中传入
#
# 维护说明（本 fork）：
# - 以“自用稳定出包”为优先，工具版本全部固定并校验 SHA-256。
# - MOD 补丁优先使用仓库内 vendor/ 的固定版本，避免上游删号/删 Release 导致断供。
# - 任何注入失败都必须让构建失败，不能发布“没有 MOD 的官包”。

set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
cd "${SCRIPT_DIR}" || { echo "错误: 无法进入脚本目录"; exit 1; }

DOWNLOAD_DIR="."
GAME_SERVER="${1:-}"
APK_URL="${2:-}"
XAPK_URL="${3:-}"
BUILD_TYPE="APK"
GAME_BUNDLE_ID=""
PACKAGE_NAME=""
GAME_VERSION=""
GAME_VERSION_CODE=""
MOD_VERSION=""
JMBQ_ROOT="JMBQ"
XAPK_LAYOUT=""
BASE_REL_PATH=""

# 固定工具版本（升级前请先在测试分支完整回归）
# TW 固定 2.12.1（新版反编译其 AndroidManifest 会报错）；
# 其它区服沿用上游最后成功构建（2026-09-22）时的 3.0.3。
APKTOOL_VERSION_TW="v2.12.1"
APKTOOL_SHA256_TW="66cf4524a4a45a7f56567d08b2c9b6ec237bcdd78cee69fd4a59c8a0243aeafa"
APKTOOL_VERSION_DEFAULT="v3.0.3"
APKTOOL_SHA256_DEFAULT="dbf930b076c6b9be08d57c449cacefc3bdd6b71ebd59b3066fc0e1f5b14f9423"
APKEEP_VERSION="1.0.0"
APKEEP_ASSET="apkeep-x86_64-unknown-linux-gnu"
APKEEP_SHA256="a23579a3ba366d25a6d69848189b983d65662f4ecf4b9e11e16510811659de4e"

# 断供保险：优先使用仓库内备份的 MOD
VENDOR_MOD="${SCRIPT_DIR}/vendor/MOD_MENU_3.4.0.zip"
VENDOR_MOD_VERSION_FILE="${SCRIPT_DIR}/vendor/MOD_VERSION"

# AOSP testkey 的证书 SHA-256（apksigner verify --print-certs 输出，小写无冒号）
EXPECTED_CERT_SHA256="a40da80a59d170caa950cf15c18c454d47a39b26989d8b640ecd745ba71bf5dc"

BUILD_TOOLS_VERSION="${BUILD_TOOLS_VERSION:-35.0.0}"
BUILD_TOOLS_DIR="${ANDROID_HOME:-}/build-tools/${BUILD_TOOLS_VERSION}"
AAPT_PATH="${BUILD_TOOLS_DIR}/aapt"

CURL_OPTS=(-fsSL --retry 3 --connect-timeout 10 --max-time 600)
GH_API_ARGS=()
if [ -n "${GITHUB_TOKEN:-}" ]; then
    GH_API_ARGS=(-H "Authorization: Bearer ${GITHUB_TOKEN}" -H "Accept: application/vnd.github+json")
fi

CURRENT_STAGE="初始化"
DIED=0
stage() {
    CURRENT_STAGE="$*"
    echo "::notice::阶段: $*"
    echo "=== 阶段: $* ==="
}
trap 'rc=$?; if [ "${rc}" -ne 0 ] && [ "${DIED}" != "1" ]; then echo "::error::构建在阶段 [${CURRENT_STAGE}] 失败，退出码 ${rc}"; fi' EXIT

die()  { DIED=1; echo "::error::[${CURRENT_STAGE}] $*"; echo "错误: $*" >&2; exit 1; }
set_env() { if [ -n "${GITHUB_ENV:-}" ]; then echo "$1=$2" >> "${GITHUB_ENV}"; fi; }
sha256_of() { sha256sum "$1" | awk '{print $1}'; }
gh_api() { curl "${CURL_OPTS[@]}" "${GH_API_ARGS[@]}" "$1"; }
version_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | tail -n 1)" = "$1" ]; }

base_apk_path() {
    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        echo "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.apk"
    else
        echo "${DOWNLOAD_DIR}/${GAME_SERVER}.apk"
    fi
}

# 检查运行环境与固定工具
CHECK_PREREQS() {
    [ -n "${ANDROID_HOME:-}" ] || die "ANDROID_HOME 未设置"

    if [ ! -d "${BUILD_TOOLS_DIR}" ]; then
        local fallback
        fallback=$(find "${ANDROID_HOME}/build-tools" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | sort -V | tail -n 1)
        [ -n "${fallback}" ] || die "未找到 Android build-tools"
        echo "警告: 未找到 build-tools ${BUILD_TOOLS_VERSION}，回退到 ${fallback}"
        BUILD_TOOLS_DIR="${fallback}"
        AAPT_PATH="${BUILD_TOOLS_DIR}/aapt"
    fi

    local t
    for t in aapt zipalign apksigner; do
        [ -x "${BUILD_TOOLS_DIR}/${t}" ] || die "缺少 build-tools 组件: ${t} (${BUILD_TOOLS_DIR})"
    done

    local c
    for c in java jq 7z unzip zip curl sha256sum; do
        command -v "${c}" >/dev/null 2>&1 || die "缺少依赖命令: ${c}"
    done
}

# 检查参数
CHECK_PARAM() {
    if [ -z "${GAME_SERVER}" ]; then
        die "服务器名称不能为空"
    fi

    if ! [[ "${GAME_SERVER}" =~ ^[A-Za-z0-9]{1,32}$ ]]; then
        die "服务器参数只能包含英文字母和数字（1-32 位）"
    fi

    # 检测是否需要使用XAPK构建模式
    case "${GAME_SERVER}" in
        "TW" | "EN" | "JP" | "KR")
            BUILD_TYPE="XAPK"
            echo "检测到需要使用XAPK构建模式: ${GAME_SERVER}"
            ;;
        *)
            if [ -z "${APK_URL}" ]; then
                die "APK下载链接不能为空"
            fi
            if ! [[ "${APK_URL}" =~ ^https?://[^[:space:]]+$ ]]; then
                die "APK下载链接必须是 http(s) 直链，且不能包含空白字符"
            fi
            BUILD_TYPE="APK"
            echo "使用标准APK构建模式: ${GAME_SERVER}"
            ;;
    esac

    if [ -n "${XAPK_URL}" ] && ! [[ "${XAPK_URL}" =~ ^https?://[^[:space:]]+$ ]]; then
        die "XAPK 直链必须是 http(s) 地址，且不能包含空白字符"
    fi

    if [ -n "${EXPECTED_BUILD_TYPE:-}" ] && [ "${EXPECTED_BUILD_TYPE}" != "${BUILD_TYPE}" ]; then
        die "当前工作流是 ${EXPECTED_BUILD_TYPE} 模式，但参数会走 ${BUILD_TYPE} 流程。请使用对应的 workflow。"
    fi
}

# 设置包名和文件名（XAPK模式使用）
SET_BUNDLE_ID() {
    case "${GAME_SERVER}" in
        "TW") GAME_BUNDLE_ID="com.hkmanjuu.azurlane.gp" ;;
        "EN") GAME_BUNDLE_ID="com.YoStarEN.AzurLane" ;;
        "JP") GAME_BUNDLE_ID="com.YoStarJP.AzurLane" ;;
        "KR") GAME_BUNDLE_ID="kr.txwy.and.blhx" ;;
        *)    die "未知的 XAPK 区服: ${GAME_SERVER}" ;;
    esac
    echo "已设置包名为: ${GAME_BUNDLE_ID}"
}

# 清理上次构建残留，避免旧分卷/旧解包目录混入
CLEAN_WORKSPACE() {
    echo "清理上次构建产物..."
    rm -rf "${DOWNLOAD_DIR}/DECODE_Output" "${DOWNLOAD_DIR}/JMBQ"
    rm -f "${DOWNLOAD_DIR}/apktool.jar" "${DOWNLOAD_DIR}/apkeep"
    rm -f "${DOWNLOAD_DIR}/MOD_MENU.archive"
    rm -f "${DOWNLOAD_DIR}/${GAME_SERVER}.apk" "${DOWNLOAD_DIR}/${GAME_SERVER}.unsigned.apk"
    rm -f "${DOWNLOAD_DIR}/${GAME_SERVER}-V."*.7z "${DOWNLOAD_DIR}/${GAME_SERVER}-V."*.7z.*
    if [ "${BUILD_TYPE}" = "XAPK" ] && [ -n "${GAME_BUNDLE_ID}" ]; then
        rm -rf "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}"
        rm -f "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.apk" "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.unsigned.apk" \
              "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk" "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk.tmp"
    fi
}

# 下载并校验 apktool（TW 用 2.12.1，其它区服用 3.0.3）
DOWNLOAD_APKTOOL() {
    local FILENAME="apktool.jar"
    local APKTOOL_VERSION APKTOOL_SHA256
    if [ "${GAME_SERVER}" = "TW" ]; then
        APKTOOL_VERSION="${APKTOOL_VERSION_TW}"
        APKTOOL_SHA256="${APKTOOL_SHA256_TW}"
    else
        APKTOOL_VERSION="${APKTOOL_VERSION_DEFAULT}"
        APKTOOL_SHA256="${APKTOOL_SHA256_DEFAULT}"
    fi
    local URL="https://github.com/iBotPeaches/Apktool/releases/download/${APKTOOL_VERSION}/apktool_${APKTOOL_VERSION#v}.jar"

    echo "正在下载 Apktool ${APKTOOL_VERSION}..."
    curl "${CURL_OPTS[@]}" -o "${DOWNLOAD_DIR}/${FILENAME}" "${URL}" || die "Apktool 下载失败"
    local ACTUAL
    ACTUAL=$(sha256_of "${DOWNLOAD_DIR}/${FILENAME}")
    [ "${ACTUAL}" = "${APKTOOL_SHA256}" ] || die "Apktool 校验失败: 期望 ${APKTOOL_SHA256}，实际 ${ACTUAL}"
    echo "Apktool ${APKTOOL_VERSION} 下载并校验成功"
}

# 下载并校验 apkeep（固定 1.0.0，新版本默认走 Google Play 需要鉴权）
DOWNLOAD_APKEEP() {
    local FILENAME="apkeep"
    local URL="https://github.com/EFForg/apkeep/releases/download/${APKEEP_VERSION}/${APKEEP_ASSET}"

    echo "正在下载 apkeep ${APKEEP_VERSION}..."
    curl "${CURL_OPTS[@]}" -o "${DOWNLOAD_DIR}/${FILENAME}" "${URL}" || die "apkeep 下载失败"
    local ACTUAL
    ACTUAL=$(sha256_of "${DOWNLOAD_DIR}/${FILENAME}")
    [ "${ACTUAL}" = "${APKEEP_SHA256}" ] || die "apkeep 校验失败: 期望 ${APKEEP_SHA256}，实际 ${ACTUAL}"
    chmod +x "${DOWNLOAD_DIR}/${FILENAME}"
    echo "apkeep 下载并校验成功"
}

# 下载 Mod Patch 文件并解压（优先使用仓库内备份）
DOWNLOAD_MOD_MENU() {
    echo "准备 MOD 补丁..."
    rm -rf "${DOWNLOAD_DIR}/JMBQ"
    rm -f "${DOWNLOAD_DIR}/MOD_MENU.archive"

    local USE_VENDOR=1
    case "${USE_LATEST_MOD:-false}" in
        1|true|True|TRUE) USE_VENDOR=0 ;;
    esac

    if [ "${USE_VENDOR}" = "1" ] && [ -f "${VENDOR_MOD}" ]; then
        cp "${VENDOR_MOD}" "${DOWNLOAD_DIR}/MOD_MENU.archive"
        MOD_VERSION=$(cat "${VENDOR_MOD_VERSION_FILE}" 2>/dev/null || echo "local")
        echo "使用仓库内置 MOD ${MOD_VERSION}（断供保险）"
    else
        echo "正在从 JMBQ01/azurlan 最新 Release 下载 MOD 补丁..."
        local RESPONSE
        RESPONSE=$(gh_api "https://api.github.com/repos/JMBQ01/azurlan/releases/latest") || die "无法获取 MOD Release 信息"
        MOD_VERSION=$(printf '%s' "${RESPONSE}" | jq -r '.tag_name // empty')
        [ -n "${MOD_VERSION}" ] || die "无法解析 MOD 版本（可能是 GitHub API 限流或仓库已删除）"

        local DOWNLOAD_LINK
        DOWNLOAD_LINK=$(printf '%s' "${RESPONSE}" | jq -r '([.assets[] | select(.name | test("\\.zip$"; "i"))] + [.assets[] | select(.name | test("\\.rar$"; "i"))]) | first | .browser_download_url // empty')
        [ -n "${DOWNLOAD_LINK}" ] || die "MOD Release ${MOD_VERSION} 中没有 .zip/.rar 资产"
        curl "${CURL_OPTS[@]}" -o "${DOWNLOAD_DIR}/MOD_MENU.archive" "${DOWNLOAD_LINK}" || die "MOD 补丁下载失败"
    fi

    case "${MOD_VERSION}" in
        *[!0-9A-Za-z._+-]*) die "MOD 版本号含非法字符: ${MOD_VERSION}" ;;
    esac

    command -v 7z >/dev/null 2>&1 || die "未找到 7z 工具，无法解压 MOD"
    7z x -y "${DOWNLOAD_DIR}/MOD_MENU.archive" -o"${DOWNLOAD_DIR}/JMBQ" >/dev/null || die "MOD 补丁解压失败"

    # 兼容补丁包多包一层目录的情况
    JMBQ_ROOT="${DOWNLOAD_DIR}/JMBQ"
    if [ ! -d "${JMBQ_ROOT}/assets" ]; then
        local ASSETS_DIR
        ASSETS_DIR=$(find "${JMBQ_ROOT}" -mindepth 2 -maxdepth 4 -type d -name assets -print -quit)
        if [ -n "${ASSETS_DIR}" ]; then
            JMBQ_ROOT=$(dirname "${ASSETS_DIR}")
            echo "MOD 补丁存在外层目录，已定位到: ${JMBQ_ROOT}"
        fi
    fi

    [ -d "${JMBQ_ROOT}/assets" ] || die "MOD 补丁缺少 assets 目录，补丁结构异常"
    local FIRST_SMALI_DIR
    FIRST_SMALI_DIR=$(find "${JMBQ_ROOT}" -type d -name 'smali_classes*' | head -n 1)
    [ -n "${FIRST_SMALI_DIR}" ] || die "MOD 补丁缺少 smali_classes 目录，补丁结构异常"

    echo "JMBQ目录内容:"
    ls -la "${JMBQ_ROOT}" 2>/dev/null || true
    set_env JMBQ_VERSION "${MOD_VERSION}"
}

# 下载APK（根据构建类型执行不同的下载逻辑）
DOWNLOAD_APK() {
    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        if [ -n "${XAPK_URL}" ]; then
            echo "使用提供的 XAPK 直链下载..."
            curl "${CURL_OPTS[@]}" -o "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk" -- "${XAPK_URL}" || die "XAPK 直链下载失败"
        else
            echo "正在使用 apkeep 下载 XAPK..."
            "${DOWNLOAD_DIR}/apkeep" -a "${GAME_BUNDLE_ID}" "${DOWNLOAD_DIR}/" || die "XAPK 下载失败"
        fi
        echo "当前目录内文件列表:"
        ls -la "${DOWNLOAD_DIR}"

        if [ -f "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk" ]; then
            XAPK_LAYOUT="xapk"
            echo "正在从 XAPK 中提取文件..."
            unzip -o -q "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk" -d "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}" || die "XAPK 解压失败"

            local BASE_APK=""
            if [ -f "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}/manifest.json" ]; then
                BASE_APK=$(jq -r '(.split_apks // [])[] | select(.id == "base") | .file' \
                    "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}/manifest.json" 2>/dev/null | head -n 1)
                [ "${BASE_APK}" = "null" ] && BASE_APK=""
            fi
            if [ -z "${BASE_APK}" ]; then
                BASE_APK=$(cd "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}" && find . -type f -name '*.apk' | sed 's#^\./##' | head -n 1)
            fi
            [ -n "${BASE_APK}" ] || die "XAPK 中未找到 base APK"
            BASE_REL_PATH="${BASE_APK}"
            mv "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}/${BASE_APK}" "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.apk" || die "无法提取 base APK"
            echo "XAPK 模式: base=${BASE_APK}"
        elif [ -f "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.apk" ]; then
            # APKPure 偶尔返回单 APK；后续重打包时补一个最小 manifest.json
            XAPK_LAYOUT="single"
            BASE_REL_PATH="${GAME_BUNDLE_ID}.apk"
            echo "警告: apkeep 返回的是单 APK，将按单 APK 重新打包为 XAPK"
        else
            die "apkeep 未生成 .xapk/.apk 文件"
        fi
    else
        local APK_FILENAME="${GAME_SERVER}.apk"
        echo "正在下载APK..."
        curl "${CURL_OPTS[@]}" -o "${DOWNLOAD_DIR}/${APK_FILENAME}" -- "${APK_URL}" || die "APK下载失败"
        echo "APK [${APK_FILENAME}] 下载完成"
    fi
}

# 删除原始 XAPK 归档（保留解包目录，供最后重新打包）
DELETE_ORIGINAL_XAPK() {
    if [ "${BUILD_TYPE}" = "XAPK" ] && [ -f "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk" ]; then
        echo "删除原始 XAPK 归档以释放磁盘（保留解包目录）..."
        rm -f "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk"
    fi
}

# 验证APK
VERIFY_APK() {
    local APK_TO_VERIFY
    APK_TO_VERIFY=$(base_apk_path)

    echo "正在验证APK: ${APK_TO_VERIFY}"
    [ -f "${APK_TO_VERIFY}" ] || die "APK文件未找到"

    local FILE_SIZE
    FILE_SIZE=$(wc -c < "${APK_TO_VERIFY}")
    [ "${FILE_SIZE}" -ge 1024 ] || die "APK文件大小异常: ${FILE_SIZE}"
    unzip -t "${APK_TO_VERIFY}" >/dev/null 2>&1 || die "APK文件损坏"
    echo "APK验证通过"
}

# 提取游戏版本（在反编译前完成，供悬浮窗注入判断使用）
GET_GAME_VERSION() {
    local APK_TO_CHECK
    APK_TO_CHECK=$(base_apk_path)
    [ -f "${APK_TO_CHECK}" ] || die "APK文件不存在: ${APK_TO_CHECK}"
    [ -x "${AAPT_PATH}" ] || die "找不到 aapt 工具: ${AAPT_PATH}"

    GAME_VERSION=$("${AAPT_PATH}" dump badging "${APK_TO_CHECK}" 2>/dev/null | \
        sed -n "s/^package:.*versionName='\([^']*\)'.*$/\1/p" | head -n 1)
    GAME_VERSION_CODE=$("${AAPT_PATH}" dump badging "${APK_TO_CHECK}" 2>/dev/null | \
        sed -n "s/^package:.*versionCode='\([0-9]*\)'.*$/\1/p" | head -n 1)

    [ -n "${GAME_VERSION}" ] || die "无法从 APK 提取 versionName"
    [ -n "${GAME_VERSION_CODE}" ] || die "无法从 APK 提取 versionCode"
    case "${GAME_VERSION}" in
        *[!0-9A-Za-z._+-]*) die "versionName 含非法字符: ${GAME_VERSION}" ;;
    esac

    echo "游戏版本: ${GAME_VERSION} (versionCode ${GAME_VERSION_CODE})"
    set_env VERSION "${GAME_VERSION}"
    set_env VERSION_CODE "${GAME_VERSION_CODE}"
}

# APK 解包
DECODE_APK() {
    local APK_TO_DECODE
    APK_TO_DECODE=$(base_apk_path)

    echo "APK反编译: ${APK_TO_DECODE}"
    java -jar "${DOWNLOAD_DIR}/apktool.jar" d -f "${APK_TO_DECODE}" -o "${DOWNLOAD_DIR}/DECODE_Output" || die "APK 反编译失败"
    echo "反编译完成。"
}

# 删除源APK
DELETE_ORIGINAL_APK() {
    local APK_TO_DELETE
    APK_TO_DELETE=$(base_apk_path)
    echo "删除原始APK文件..."
    rm -f "${APK_TO_DELETE}"
}

# 返回下一个未被占用的 smali_classesN（从 2 开始，先补空洞）
NEXT_SMALI_DIR() {
    local TARGET_DIR="$1"
    local N=2
    while [ -d "${TARGET_DIR}/smali_classes${N}" ]; do
        N=$((N + 1))
    done
    echo "smali_classes${N}"
}

# 合入MOD
PATCH_APK() {
    echo "正在合入MOD补丁..."
    local TARGET_DIR="${DOWNLOAD_DIR}/DECODE_Output"
    mkdir -p "${TARGET_DIR}/smali" "${TARGET_DIR}/assets"

    cp -a "${JMBQ_ROOT}/assets/." "${TARGET_DIR}/assets/" || die "复制 MOD 资源文件失败"
    echo "复制资源文件完成"

    local MOD_SMALI_DIRS=()
    while IFS= read -r DIR; do
        [ -n "${DIR}" ] && MOD_SMALI_DIRS+=("${DIR}")
    done < <(find "${JMBQ_ROOT}" -type d -name 'smali_classes*' | sort)

    [ "${#MOD_SMALI_DIRS[@]}" -gt 0 ] || die "MOD 补丁中未找到 smali_classes 目录"
    for DIR in "${MOD_SMALI_DIRS[@]}"; do
        local DEST_DIR
        DEST_DIR=$(NEXT_SMALI_DIR "${TARGET_DIR}")
        mkdir -p "${TARGET_DIR}/${DEST_DIR}"
        cp -a "${DIR}/." "${TARGET_DIR}/${DEST_DIR}/" || die "复制 MOD smali 失败: ${DIR}"
        echo "MOD smali: ${DIR} -> ${DEST_DIR}"
    done

    local MATCHES=()
    while IFS= read -r FILE; do
        [ -n "${FILE}" ] && MATCHES+=("${FILE}")
    done < <(find "${TARGET_DIR}" -type f -name 'UnityPlayerActivity.smali')

    if [ "${#MATCHES[@]}" -ne 1 ]; then
        printf '找到 %s 个 UnityPlayerActivity.smali:\n' "${#MATCHES[@]}"
        printf '  %s\n' "${MATCHES[@]}"
        die "UnityPlayerActivity.smali 必须唯一，请检查 MOD 补丁结构"
    fi

    local SMALI_FILE="${MATCHES[0]}"
    echo "已找到 UnityPlayerActivity.smali: ${SMALI_FILE}"

    if grep -q 'invoke-static {}, Lcom/android/support/Main;->Start()V' "${SMALI_FILE}"; then
        echo "MOD 启动代码已存在，跳过 smali 注入"
    else
        grep -q '\.method public constructor <init>()V' "${SMALI_FILE}" || die "未找到 UnityPlayerActivity 构造函数"
        sed -i -e "/\.method public constructor <init>()V/,/\.end method/{" \
               -e "/\.locals 0/a\    invoke-static {}, Lcom/android/support/Main;->Start()V" \
               -e "}" "${SMALI_FILE}" || die "添加 smali 代码失败"
        grep -q 'invoke-static {}, Lcom/android/support/Main;->Start()V' "${SMALI_FILE}" || die "MOD 启动代码注入失败（构造器格式可能已变化）"
        echo "smali代码添加成功"
    fi

    local MANIFEST_FILE="${TARGET_DIR}/AndroidManifest.xml"
    [ -f "${MANIFEST_FILE}" ] || die "找不到 AndroidManifest.xml"

    # 3.4.0 起 MOD 使用无悬浮权限方案，不再注入 Launcher service / SYSTEM_ALERT_WINDOW
    if version_ge "${GAME_VERSION}" "3.4.0"; then
        echo "游戏版本 ${GAME_VERSION} >= 3.4.0，跳过悬浮窗权限/Launcher service 注入"
    else
        if grep -q 'com.android.support.Launcher' "${MANIFEST_FILE}"; then
            echo "悬浮窗组件已存在，跳过注入"
        else
            sed -i 's#</application>#    <service android:name="com.android.support.Launcher" android:enabled="true" android:exported="false" android:stopWithTask="true"/>\n    </application>\n    <uses-permission android:name="android.permission.SYSTEM_ALERT_WINDOW"/>#' "${MANIFEST_FILE}" \
                || die "修改 AndroidManifest.xml 失败"
            grep -q 'com.android.support.Launcher' "${MANIFEST_FILE}" || die "悬浮窗组件注入失败"
            echo "悬浮窗组件注入成功"
        fi
    fi
    echo "补丁完成。"
}

# 注入MT文件提供器
INJECT_MT_PROVIDER() {
    echo "正在注入 MTDataFilesProvider..."
    local TARGET_DIR="${DOWNLOAD_DIR}/DECODE_Output"
    local MANIFEST_FILE="${TARGET_DIR}/AndroidManifest.xml"
    local PROVIDER_SRC="${SCRIPT_DIR}/MTDataFilesProvider/bin"

    [ -f "${MANIFEST_FILE}" ] || { echo "找不到 ${MANIFEST_FILE}"; return 1; }
    [ -d "${PROVIDER_SRC}" ] || { echo "未找到 MTDataFilesProvider/bin"; return 1; }

    local CURRENT_PKG=""
    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        CURRENT_PKG="${GAME_BUNDLE_ID}"
    else
        CURRENT_PKG=$(sed -n 's/.*package="\([^"]*\)".*/\1/p' "${MANIFEST_FILE}" | head -n 1)
    fi
    [ -n "${CURRENT_PKG}" ] || { echo "无法识别包名，取消注入"; return 1; }
    echo "识别到目标包名: ${CURRENT_PKG}"

    mkdir -p "${TARGET_DIR}/smali"
    local DEST_DIR
    DEST_DIR=$(NEXT_SMALI_DIR "${TARGET_DIR}")
    mkdir -p "${TARGET_DIR}/${DEST_DIR}"
    cp -a "${PROVIDER_SRC}" "${TARGET_DIR}/${DEST_DIR}/" || { echo "复制 MT provider smali 失败"; return 1; }
    [ -f "${TARGET_DIR}/${DEST_DIR}/bin/mt/file/content/MTDataFilesProvider.smali" ] || { echo "MT provider smali 未落盘"; return 1; }
    echo "MT provider smali 已复制到 ${DEST_DIR}"

    local PROVIDER_XML="<provider android:name=\"bin.mt.file.content.MTDataFilesProvider\" android:authorities=\"${CURRENT_PKG}.MTDataFilesProvider\" android:exported=\"true\" android:grantUriPermissions=\"true\" android:permission=\"android.permission.MANAGE_DOCUMENTS\"><intent-filter><action android:name=\"android.content.action.DOCUMENTS_PROVIDER\"/></intent-filter></provider>"
    local ACTIVITY_XML="<activity android:name=\"bin.mt.file.content.MTDataFilesWakeUpActivity\" android:exported=\"true\" android:excludeFromRecents=\"true\" android:theme=\"@android:style/Theme.Translucent.NoTitleBar\" />"

    local INJECT_XML=""
    grep -q 'bin.mt.file.content.MTDataFilesProvider' "${MANIFEST_FILE}" || INJECT_XML="${INJECT_XML}${PROVIDER_XML}"
    grep -q 'bin.mt.file.content.MTDataFilesWakeUpActivity' "${MANIFEST_FILE}" || INJECT_XML="${INJECT_XML}${ACTIVITY_XML}"

    if [ -n "${INJECT_XML}" ]; then
        sed -i "s|</application>|${INJECT_XML}</application>|g" "${MANIFEST_FILE}" || { echo "修改 AndroidManifest.xml 失败"; return 1; }
    fi

    grep -q 'bin.mt.file.content.MTDataFilesProvider' "${MANIFEST_FILE}" || { echo "provider 注入失败"; return 1; }
    grep -q 'bin.mt.file.content.MTDataFilesWakeUpActivity' "${MANIFEST_FILE}" || { echo "activity 注入失败"; return 1; }
    grep -q "authorities=\"${CURRENT_PKG}.MTDataFilesProvider\"" "${MANIFEST_FILE}" || { echo "provider authority 注入失败"; return 1; }
    echo "AndroidManifest.xml 注入成功"
    return 0
}

# 打包APK
BUILD_APK() {
    local OUTPUT_APK
    OUTPUT_APK=$(base_apk_path)

    echo "正在重新构建已打补丁的 APK 文件: ${OUTPUT_APK}"
    java -jar "${DOWNLOAD_DIR}/apktool.jar" b -f "${DOWNLOAD_DIR}/DECODE_Output" -o "${OUTPUT_APK}" || die "APK 构建失败"
    echo "APK 构建成功"
}

# 校验 dex 中确实存在某个类
VERIFY_DEX_CLASS() {
    local APK_FILE="$1"
    local CLASS_DESCRIPTOR="$2"
    local TMP_DIR
    TMP_DIR=$(mktemp -d)

    if unzip -o -q "${APK_FILE}" 'classes*.dex' -d "${TMP_DIR}" 2>/dev/null; then
        local DEX
        for DEX in "${TMP_DIR}"/classes*.dex; do
            [ -f "${DEX}" ] || continue
            if [ -x "${BUILD_TOOLS_DIR}/dexdump" ]; then
                "${BUILD_TOOLS_DIR}/dexdump" "${DEX}" 2>/dev/null | grep -qF "${CLASS_DESCRIPTOR}" && { rm -rf "${TMP_DIR}"; return 0; }
            elif command -v strings >/dev/null 2>&1; then
                strings "${DEX}" | grep -qF "${CLASS_DESCRIPTOR}" && { rm -rf "${TMP_DIR}"; return 0; }
            else
                grep -aqF "${CLASS_DESCRIPTOR}" "${DEX}" && { rm -rf "${TMP_DIR}"; return 0; }
            fi
        done
    fi

    rm -rf "${TMP_DIR}"
    return 1
}

# 优化并签名单个 APK
SIGN_ONE_APK() {
    local INPUT_APK="$1"
    local UNSIGNED_APK="${INPUT_APK%.apk}.unsigned.apk"
    local PRIVATE_KEY="${SCRIPT_DIR}/key/testkey.pk8"
    local CERTIFICATE="${SCRIPT_DIR}/key/testkey.x509.pem"

    [ -f "${INPUT_APK}" ] || die "找不到待签名 APK: ${INPUT_APK}"
    [ -f "${PRIVATE_KEY}" ] && [ -f "${CERTIFICATE}" ] || die "找不到签名密钥 key/testkey.*"

    echo "正在优化 ${INPUT_APK} ..."
    local ZIPALIGN_LOG
    if ! ZIPALIGN_LOG=$(zipalign -f 4 "${INPUT_APK}" "${UNSIGNED_APK}" 2>&1); then
        printf '%s\n' "${ZIPALIGN_LOG}" >&2
        die "zipalign 失败: ${INPUT_APK} ($(printf '%s' "${ZIPALIGN_LOG}" | tail -n 3 | tr '\n' ' '))"
    fi
    apksigner sign --key "${PRIVATE_KEY}" --cert "${CERTIFICATE}" "${UNSIGNED_APK}" || die "apksigner 签名失败: ${INPUT_APK}"

    local CERT_INFO
    CERT_INFO=$(apksigner verify --print-certs "${UNSIGNED_APK}" 2>&1) || die "apksigner verify 失败: ${INPUT_APK}"
    printf '%s' "${CERT_INFO}" | grep -qi "SHA-256 digest: ${EXPECTED_CERT_SHA256}" || die "签名证书指纹不匹配: ${INPUT_APK}"

    rm -f "${INPUT_APK}" || die "删除旧 APK 失败: ${INPUT_APK}"
    mv -f "${UNSIGNED_APK}" "${INPUT_APK}" || die "替换签名 APK 失败: ${INPUT_APK}"
    echo "签名成功: ${INPUT_APK}"
}

# 优化并签名 APK（XAPK 模式下 base 与所有 split 必须使用同一签名）
OPTIMIZE_AND_SIGN_APK() {
    local BASE_APK
    BASE_APK=$(base_apk_path)

    [ -f "${BASE_APK}" ] || die "找不到输入APK文件: ${BASE_APK}"
    SIGN_ONE_APK "${BASE_APK}"

    if [ "${BUILD_TYPE}" = "XAPK" ] && [ -d "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}" ]; then
        local SPLIT_APK
        while IFS= read -r SPLIT_APK; do
            [ -n "${SPLIT_APK}" ] || continue
            echo "重新签名 split: ${SPLIT_APK}"
            SIGN_ONE_APK "${SPLIT_APK}"
        done < <(find "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}" -type f -name '*.apk' | sort)
    fi
}

# 重命名APK（APK模式使用）
RENAME_APK() {
    if [ "${BUILD_TYPE}" = "APK" ] && [ -f "${DOWNLOAD_DIR}/${GAME_SERVER}.apk" ]; then
        if [ -x "${AAPT_PATH}" ]; then
            PACKAGE_NAME=$("${AAPT_PATH}" dump badging "${DOWNLOAD_DIR}/${GAME_SERVER}.apk" | grep "package: name=" | cut -d"'" -f2 | head -1)
            if [ -z "${PACKAGE_NAME}" ] || [ "${PACKAGE_NAME}" = "''" ]; then
                PACKAGE_NAME="${GAME_SERVER}"
                echo "警告：无法从APK提取包名，使用服务器名称作为包名"
            fi
            case "${PACKAGE_NAME}" in
                *[!A-Za-z0-9._]*) PACKAGE_NAME="${GAME_SERVER}" ;;
            esac
            mv "${DOWNLOAD_DIR}/${GAME_SERVER}.apk" "${DOWNLOAD_DIR}/${PACKAGE_NAME}.apk" || die "重命名 APK 失败"
            echo "重命名成功 [${PACKAGE_NAME}.apk]"
        else
            die "找不到aapt工具: ${AAPT_PATH}"
        fi
    fi
}

# 移动修改后的APK到源目录并重新打包XAPK（XAPK模式使用）
REPACK_XAPK() {
    if [ "${BUILD_TYPE}" != "XAPK" ]; then
        return 0
    fi

    echo "正在重新打包XAPK..."
    local XAPK_DIR="${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}"
    mkdir -p "${XAPK_DIR}"

    # 单 APK 回退模式：补一个最小 manifest.json
    if [ "${XAPK_LAYOUT}" = "single" ]; then
        jq -n \
            --arg pkg "${GAME_BUNDLE_ID}" \
            --arg vn "${GAME_VERSION}" \
            --arg vc "${GAME_VERSION_CODE}" \
            --arg file "${BASE_REL_PATH}" \
            '{xapk_version: 2, package_name: $pkg, name: $pkg, version_code: $vc, version_name: $vn,
              min_sdk_version: "", target_sdk_version: "", permissions: [],
              split_apks: [{file: $file, id: "base"}]}' > "${XAPK_DIR}/manifest.json" || die "生成 manifest.json 失败"
    fi

    mkdir -p "$(dirname "${XAPK_DIR}/${BASE_REL_PATH}")"
    mv -f "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.apk" "${XAPK_DIR}/${BASE_REL_PATH}" || die "将 base APK 放回 XAPK 目录失败"

    rm -f "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk.tmp" "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk"
    ( cd "${XAPK_DIR}" && zip -r -X "../${GAME_BUNDLE_ID}.xapk.tmp" ./* ) || die "重新打包 XAPK 失败"
    mv -f "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk.tmp" "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk" || die "XAPK 输出失败"
    unzip -t "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk" >/dev/null 2>&1 || die "生成的 XAPK 校验失败"
    echo "XAPK重新打包完成"
}

# 生成7z分卷压缩包
CREATE_SPLIT_ARCHIVES() {
    local FINAL_FILE
    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        FINAL_FILE="${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk"
    else
        if [ -f "${DOWNLOAD_DIR}/${PACKAGE_NAME}.apk" ]; then
            FINAL_FILE="${DOWNLOAD_DIR}/${PACKAGE_NAME}.apk"
        else
            FINAL_FILE="${DOWNLOAD_DIR}/${GAME_SERVER}.apk"
        fi
    fi

    [ -f "${FINAL_FILE}" ] || die "最终文件未找到: ${FINAL_FILE}"
    [ -n "${GAME_VERSION}" ] || die "游戏版本为空，拒绝生成分卷"

    echo "正在压缩 ${FINAL_FILE}"
    rm -f "${DOWNLOAD_DIR}/${GAME_SERVER}-V.${GAME_VERSION}.7z" "${DOWNLOAD_DIR}/${GAME_SERVER}-V.${GAME_VERSION}.7z."*
    7z a -v800M "${DOWNLOAD_DIR}/${GAME_SERVER}-V.${GAME_VERSION}.7z" "${FINAL_FILE}" || die "7z 压缩失败"
    echo "分卷压缩完成: ${GAME_SERVER}-V.${GAME_VERSION}.7z"
}

# 打印Logo
PRINT_LOGO() {
    cat << "EOF"

 ________  ________  ___  ___  ________  ___       ________  ________   _______              ___  _____ ______   ________  ________
|\   __  \|\_____  \|\  \|\  \|\   __  \|\  \     |\   __  \|\   ___  \|\  ___ \            |\  \|\   _ \  _   \|\   __  \|\   __  \
\ \  \|\  \\___/  /\ \  \\  \ \  \|\  \ \  \    \ \  \|\  \ \  \\ \  \ \   __/|           \ \  \ \  \\__\ \  \ \  \|\ /\ \  \|\  \
 \ \   __  \   /  / /\ \  \\  \ \   _  _\ \  \    \ \   __  \ \  \\ \  \ \  \_|/__       __ \ \  \ \  \\|__| \  \ \   __  \ \  \\  \\
  \ \  \ \  \ /  /_/__\ \  \\  \ \  \\  \\ \  \____\ \  \ \  \ \  \\ \  \ \  \_|\ \     |\  \\\_\  \ \  \    \ \  \ \  \|\  \ \  \\  \\
   \ \__\ \__\\________\ \_______\ \__\\ _\\ \_______\ \__\ \__\ \__\\ \__\ \_______\    \ \________\ \__\    \ \__\ \_______\ \_____  \
    \|__|\|__\|\|_______|\|_______|\|__|\|__\|_______|\|__|\|__|\|__| \|__\|_______|     \|________|\|__|     \|__\|_______|\|___| \__\
                                                                                                                                    \|__|


EOF
}

# 主执行函数
main() {
    PRINT_LOGO

    stage "检查参数与环境"
    CHECK_PARAM
    CHECK_PREREQS

    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        SET_BUNDLE_ID
    fi

    CLEAN_WORKSPACE

    stage "下载工具与 MOD 补丁"
    DOWNLOAD_APKTOOL
    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        DOWNLOAD_APKEEP
    fi
    DOWNLOAD_MOD_MENU

    stage "下载游戏包"
    DOWNLOAD_APK
    DELETE_ORIGINAL_XAPK
    VERIFY_APK
    GET_GAME_VERSION

    stage "反编译游戏 APK"
    DECODE_APK
    DELETE_ORIGINAL_APK

    stage "注入 MOD 与 MT provider"
    PATCH_APK
    INJECT_MT_PROVIDER || die "MT 文件提供器注入失败"

    stage "重建与校验"
    BUILD_APK
    VERIFY_DEX_CLASS "$(base_apk_path)" "Lcom/android/support/Main;" || die "构建产物中未找到 MOD 主类，MOD 注入失败"
    VERIFY_DEX_CLASS "$(base_apk_path)" "Lbin/mt/file/content/MTDataFilesProvider;" || die "构建产物中未找到 MT provider 类，注入失败"

    stage "签名与重打包"
    echo "清理反编译目录以释放磁盘（重建产物已生成，不再需要）..."
    rm -rf "${DOWNLOAD_DIR}/DECODE_Output"
    df -h "${DOWNLOAD_DIR}" | tail -n 1 || true
    OPTIMIZE_AND_SIGN_APK
    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        REPACK_XAPK
    else
        RENAME_APK
    fi

    stage "生成 7z 分卷"
    CREATE_SPLIT_ARCHIVES
    set_env BUILD_TYPE "${BUILD_TYPE}"
    echo "构建完成！构建类型: ${BUILD_TYPE}, 游戏版本: ${GAME_VERSION}, MOD版本: ${MOD_VERSION}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main
fi
