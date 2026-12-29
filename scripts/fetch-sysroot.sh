#!/usr/bin/env bash
# fetch-sysroot.sh — 下载并解包 gtk-cross 发布的 sysroot。
#
# 这个脚本刻意保持自包含：不依赖仓库检出、Python、gh 或 jq，只需要
# bash、curl、zstd、tar 与 coreutils（Windows 宿主上是 Git Bash 自带的
# 那一套）。仓库根的 composite action（action.yml）只是它的薄封装；
# Tangled spindle 等其它 CI 可以直接按 tag 拉取本脚本运行。
#
# 用法：
#   fetch-sysroot.sh --target auto --out ./gtk-sysroot --env-file ./gtk-env.sh
#
# 环境变量覆盖（便于镜像与离线测试）：
#   GTK_CROSS_REPO         仓库，默认 Hammerklavier-cn/gtk-cross
#   GTK_CROSS_API_URL      API 基址，默认 https://api.github.com
#   GTK_CROSS_DOWNLOAD_URL release 下载基址，默认 https://github.com/<repo>/releases/download
#   GTK_CROSS_TOKEN        GitHub token（只影响 API/release 请求，公开资产可省略）
#   GTK_CROSS_HOST_OS      覆盖宿主检测（linux / windows / macos；测试/镜像用）
#   GTK_CROSS_HOST_ARCH    覆盖宿主架构检测（x86_64 / aarch64）
set -euo pipefail

log() { printf '[gtk-cross] %s\n' "$*" >&2; }
die() { printf '[gtk-cross] error: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
用法: fetch-sysroot.sh [选项]

  --target NAME      auto（默认）| msys2-mingw64 | msys2-ucrt64 |
                     linux-native | linux-native-x86_64 | linux-native-aarch64 |
                     linux-mingw-x64 | linux-aarch64
  --arch NAME        auto（默认）| x86_64 | aarch64。只对 linux-native 有意义
  --variant NAME     ""（默认，基线）| x86-64-v3 | x86-64-v4。
                     只支持 msys2-ucrt64 与 linux-native-x86_64
  --version TAG      release tag，默认 latest
  --out DIR          sysroot 解包到的目录（默认 ./gtk-sysroot）
  --env-file FILE    生成的可 source 环境文件（默认 <out 的父目录>/gtk-env.sh）
  --force            即使已存在匹配的 sysroot 也重新下载
  --resolve-only     只解析 tag/资产名/sha256 并打印 KEY=VALUE，不下载
  --repo OWNER/REPO  覆盖仓库（默认 Hammerklavier-cn/gtk-cross）
  --token TOKEN      GitHub token（解析 latest 与下载时使用）
  --github-env FILE      追加 GITHUB_ENV 格式的键值
  --github-path FILE     追加 GITHUB_PATH 条目（Windows 目标的 bin/）
  --github-output FILE   追加 name=value 形式的 step outputs
  -h, --help         显示本帮助
EOF
}

# --- 默认值 -----------------------------------------------------------------
REPO=${GTK_CROSS_REPO:-Hammerklavier-cn/gtk-cross}
API_URL=${GTK_CROSS_API_URL:-https://api.github.com}
DOWNLOAD_URL=${GTK_CROSS_DOWNLOAD_URL:-}
TOKEN=${GTK_CROSS_TOKEN:-${GITHUB_TOKEN:-}}
TARGET=auto
ARCH=auto
VARIANT=
VERSION=latest
OUT=
ENV_FILE=
FORCE=0
RESOLVE_ONLY=0
GITHUB_ENV_FILE=
GITHUB_PATH_FILE=
GITHUB_OUTPUT_FILE=

# --- 参数 -------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        --target)      TARGET=${2:?--target 需要一个值}; shift 2 ;;
        --arch)        ARCH=${2:?--arch 需要一个值}; shift 2 ;;
        --variant)     VARIANT=${2:-}; shift 2 ;;
        --version)     VERSION=${2:?--version 需要一个值}; shift 2 ;;
        --out)         OUT=${2:?--out 需要一个值}; shift 2 ;;
        --env-file)    ENV_FILE=${2:?--env-file 需要一个值}; shift 2 ;;
        --repo)        REPO=${2:?--repo 需要一个值}; shift 2 ;;
        --token)       TOKEN=${2:-}; shift 2 ;;
        --github-env)  GITHUB_ENV_FILE=${2:?--github-env 需要一个值}; shift 2 ;;
        --github-path) GITHUB_PATH_FILE=${2:?--github-path 需要一个值}; shift 2 ;;
        --github-output) GITHUB_OUTPUT_FILE=${2:?--github-output 需要一个值}; shift 2 ;;
        --force)       FORCE=1; shift ;;
        --resolve-only) RESOLVE_ONLY=1; shift ;;
        -h|--help)     usage; exit 0 ;;
        *) die "未知参数：$1（--help 查看用法）" ;;
    esac
done

# --- 宿主 / 目标解析（先做校验，失败时不应发起任何网络请求） ---------------
host_os() {
    case "$(uname -s 2>/dev/null || echo unknown)" in
        Linux*)  echo linux ;;
        Darwin*) echo macos ;;
        MINGW*|MSYS*|CYGWIN*) echo windows ;;
        *) echo unknown ;;
    esac
}

host_arch() {
    case "$(uname -m 2>/dev/null || echo unknown)" in
        x86_64|amd64) echo x86_64 ;;
        aarch64|arm64) echo aarch64 ;;
        *) uname -m ;;
    esac
}

HOST_OS=${GTK_CROSS_HOST_OS:-$(host_os)}
HOST_ARCH=${GTK_CROSS_HOST_ARCH:-$(host_arch)}

case "$TARGET" in
    auto)
        case "$HOST_OS" in
            linux)   RESOLVED=linux-native ;;
            windows) RESOLVED=msys2-ucrt64 ;;
            *) die "auto 无法在宿主 $(uname -s 2>/dev/null || echo unknown) 上确定目标；请显式指定 --target" ;;
        esac
        ;;
    msys2-mingw64|msys2-ucrt64|linux-mingw-x64|linux-aarch64)
        RESOLVED=$TARGET
        ;;
    linux-native|linux-native-x86_64|linux-native-aarch64)
        RESOLVED=$TARGET
        ;;
    *) die "未知 --target '$TARGET'（--help 查看支持的目标）" ;;
esac

TARGET_ARCH=
case "$RESOLVED" in
    linux-native)
        if [ "$ARCH" = auto ]; then
            case "$HOST_ARCH" in
                x86_64|aarch64) TARGET_ARCH=$HOST_ARCH ;;
                *) die "无法从宿主架构 '$HOST_ARCH' 推导 linux-native 资产；请用 --arch 指定 x86_64/aarch64" ;;
            esac
        else
            case "$ARCH" in
                x86_64|aarch64) TARGET_ARCH=$ARCH ;;
                *) die "未知 --arch '$ARCH'（支持 x86_64、aarch64）" ;;
            esac
        fi
        RESOLVED="linux-native-$TARGET_ARCH"
        ;;
    linux-native-x86_64) TARGET_ARCH=x86_64 ;;
    linux-native-aarch64|linux-aarch64) TARGET_ARCH=aarch64 ;;
    linux-mingw-x64) TARGET_ARCH=x86_64 ;;
esac

# --arch 只用于推导 linux-native 资产；显式 target 时它只能与资产一致。
if [ "$ARCH" != auto ] && [ "$RESOLVED" != linux-native ] \
    && [ "$TARGET_ARCH" != "$ARCH" ]; then
    die "--arch 只对 linux-native 有意义（当前 target=$RESOLVED，资产架构=${TARGET_ARCH:-未知}）"
fi

case "$VARIANT" in
    ""|x86-64-v3|x86-64-v4) ;;
    *) die "未知 variant '$VARIANT'（支持空、x86-64-v3、x86-64-v4）" ;;
esac
if [ -n "$VARIANT" ]; then
    case "$RESOLVED" in
        msys2-ucrt64|linux-native-x86_64) ;;
        *) die "variant '$VARIANT' 只支持 msys2-ucrt64 与 linux-native(x86_64)，当前 target=$RESOLVED" ;;
    esac
fi

case "$RESOLVED" in
    msys2-mingw64) ASSET_BASE=gtk-cross-msys2-mingw64; TARGET_OS=windows ;;
    msys2-ucrt64)  ASSET_BASE=gtk-cross-msys2-ucrt64;  TARGET_OS=windows ;;
    linux-mingw-x64) ASSET_BASE=gtk-cross-linux-mingw-x64; TARGET_OS=windows ;;
    linux-native-x86_64|linux-native-aarch64) ASSET_BASE="gtk-cross-$RESOLVED"; TARGET_OS=linux ;;
    linux-aarch64) ASSET_BASE=gtk-cross-linux-aarch64; TARGET_OS=linux ;;
    *) die "未知 target '$TARGET'" ;;
esac

ASSET_SUFFIX=
[ -n "$VARIANT" ] && ASSET_SUFFIX="-$VARIANT"
ARCHIVE_ROOT="${ASSET_BASE}${ASSET_SUFFIX}"

# --- 网络 -------------------------------------------------------------------
AUTH_ARGS=()
if [ -n "$TOKEN" ]; then
    AUTH_ARGS=(-H "Authorization: Bearer $TOKEN")
fi

curl_retry() {
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 30 \
        "${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"}" "$@"
}

if [ -z "$DOWNLOAD_URL" ]; then
    DOWNLOAD_URL="https://github.com/$REPO/releases/download"
fi

resolve_tag() {
    if [ "$VERSION" != latest ]; then
        printf '%s' "$VERSION"
        return 0
    fi
    local url="$API_URL/repos/$REPO/releases/latest" json tag
    json=$(curl_retry "$url") \
        || die "无法解析 latest release：$url（可用 --version 固定 tag，或检查 GTK_CROSS_API_URL）"
    tag=$(printf '%s' "$json" \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
        | head -n 1)
    [ -n "$tag" ] || die "latest release 响应中没有 tag_name"
    printf '%s' "$tag"
}

file_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# release 资产可能刚上传完、CDN 仍有几秒不可用；对 404 也做有限重试
# （curl 的 --retry 默认只重试 5xx/超时）。
fetch_url() {
    local url=$1 out=$2 attempt
    for attempt in 1 2 3 4; do
        if curl_retry "$url" -o "$out"; then
            return 0
        fi
        if [ "$attempt" -lt 4 ]; then
            sleep 3
        fi
    done
    return 1
}

# 资产名 = <ARCHIVE_ROOT>-<tag 中的 / 换成 ->.tar.zst
asset_name_for_tag() {
    printf '%s-%s.tar.zst' "$ARCHIVE_ROOT" "${1//\//-}"
}

# 从 releases JSON 里按出现顺序取出 tag_name。用 grep 而不是 JSON 解析器：
# 只依赖字段名与取值，不受 GitHub API 的缩进/压缩格式影响。
json_tag_names() {
    grep -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' \
        | sed 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)"/\1/'
}

# release 是否稳定（非 draft / prerelease）且资产与 SHA256SUMS 都已上传。
# 只看 API 元数据，避开 CDN 传播延迟。
release_has_asset() {
    local tag=$1 meta asset encoded
    asset=$(asset_name_for_tag "$tag")
    # tag 里可能有 '/'（RELEASE_TAG 允许），作为 API 路径参数必须转义。
    encoded=$(printf '%s' "$tag" | sed 's|/|%2F|g')
    meta=$(curl_retry "$API_URL/repos/$REPO/releases/tags/$encoded") || return 1
    printf '%s' "$meta" | grep -q '"draft"[[:space:]]*:[[:space:]]*true' && return 1
    printf '%s' "$meta" | grep -q '"prerelease"[[:space:]]*:[[:space:]]*true' && return 1
    printf '%s' "$meta" | grep -qF "\"$asset\"" || return 1
    printf '%s' "$meta" | grep -qF '"SHA256SUMS"' || return 1
    return 0
}

resolve_tag() {
    if [ "$VERSION" != latest ]; then
        printf '%s' "$VERSION"
        return 0
    fi

    local latest tag cand list
    latest=$(curl_retry "$API_URL/repos/$REPO/releases/latest") \
        || die "无法解析 latest release：$API_URL/repos/$REPO/releases/latest（可用 --version 固定 tag，或检查 GTK_CROSS_API_URL）"
    tag=$(printf '%s' "$latest" | json_tag_names | sed -n '1p')
    if [ -n "$tag" ] && release_has_asset "$tag"; then
        printf '%s' "$tag"
        return 0
    fi

    # 发布 job 是"先 publish、后上传资产"：latest 可能短暂（或很久）指向
    # 一个还没有资产的 release。回退到最近一个稳定、资产齐全的版本。
    log "latest release ${tag:-?} 的资产尚不完整，改用最近一个资产齐全的稳定 release"
    list=$(curl_retry "$API_URL/repos/$REPO/releases?per_page=100") \
        || die "无法列出 releases：$API_URL/repos/$REPO/releases"
    for cand in $(printf '%s' "$list" | json_tag_names); do
        [ "$cand" = "$tag" ] && continue
        if release_has_asset "$cand"; then
            printf '%s' "$cand"
            return 0
        fi
    done
    die "没有找到包含本 target/variant 资产的稳定 release；可用 --version 显式指定 tag"
}

fetch_sha() {
    local tag_safe=$1 asset=$2 tmp sha
    tmp=$(mktemp "${TMPDIR:-/tmp}/gtk-cross-sums.XXXXXX")
    if ! fetch_url "$DOWNLOAD_URL/$tag_safe/SHA256SUMS" "$tmp"; then
        rm -f "$tmp"
        die "无法下载 SHA256SUMS：$DOWNLOAD_URL/$tag_safe/SHA256SUMS"
    fi
    # 兼容 GNU sha256sum 的二进制模式前缀（*文件名）。
    sha=$(awk -v f="$asset" '{ n=$2; sub(/^\*/, "", n); if (n == f) { print $1; exit } }' "$tmp")
    rm -f "$tmp"
    [ -n "$sha" ] || die "SHA256SUMS 中没有资产 $asset"
    printf '%s' "$sha"
}

TAG=$(resolve_tag)
TAG_SAFE=${TAG//\//-}
ASSET="${ARCHIVE_ROOT}-${TAG_SAFE}.tar.zst"
SHA=$(fetch_sha "$TAG_SAFE" "$ASSET")

log "target : $RESOLVED"
log "version: $TAG"
log "asset  : $ASSET"

# --- resolve-only -----------------------------------------------------------
if [ "$RESOLVE_ONLY" -eq 1 ]; then
    if [ -n "$GITHUB_OUTPUT_FILE" ]; then
        {
            echo "tag=$TAG"
            echo "asset=$ASSET"
            echo "sha256=$SHA"
            echo "archive_root=$ARCHIVE_ROOT"
        } >> "$GITHUB_OUTPUT_FILE"
    else
        printf 'TAG=%s\nASSET=%s\nSHA256=%s\nARCHIVE_ROOT=%s\n' \
            "$TAG" "$ASSET" "$SHA" "$ARCHIVE_ROOT"
    fi
    exit 0
fi

# --- 路径规范化 -------------------------------------------------------------
[ -n "$OUT" ] || OUT="$(pwd)/gtk-sysroot"
case "$OUT" in
    /|"") die "拒绝把 --out 指向根目录" ;;
esac
mkdir -p "$(dirname "$OUT")"
OUT="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
[ -n "$ENV_FILE" ] || ENV_FILE="$(dirname "$OUT")/gtk-env.sh"
mkdir -p "$(dirname "$ENV_FILE")"
ENV_FILE="$(cd "$(dirname "$ENV_FILE")" && pwd)/$(basename "$ENV_FILE")"

# --- 下载 / 解包（幂等：sha256 标记命中则跳过） -----------------------------
TMP_DIR=
# 注意：EXIT trap 的最后一个命令若返回非零会改写脚本退出码，故用 if。
cleanup() { if [ -n "$TMP_DIR" ]; then rm -rf "$TMP_DIR"; fi; }
trap cleanup EXIT

if [ "$FORCE" -eq 0 ] && [ -f "$OUT/.gtk-cross-sha256" ] \
    && [ "$(cat "$OUT/.gtk-cross-sha256")" = "$SHA" ] && [ -d "$OUT/lib" ]; then
    log "已存在匹配的 sysroot（sha256 ${SHA:0:12}…），跳过下载：$OUT"
else
    command -v zstd >/dev/null 2>&1 \
        || die "解包 .tar.zst 需要 zstd（Windows 上可 choco install zstd，Linux 用发行版包管理器）"
    TMP_DIR=$(mktemp -d "$(dirname "$OUT")/.gtk-cross-download.XXXXXX")
    log "下载 $ASSET"
    if ! fetch_url "$DOWNLOAD_URL/$TAG_SAFE/$ASSET" "$TMP_DIR/$ASSET"; then
        die "无法下载资产：$DOWNLOAD_URL/$TAG_SAFE/$ASSET"
    fi
    ACTUAL=$(file_sha256 "$TMP_DIR/$ASSET")
    [ "$ACTUAL" = "$SHA" ] \
        || die "sha256 校验失败：期望 $SHA，实际 $ACTUAL（SHA256SUMS 或资产可能已更新，重试即可）"
    zstd -dc "$TMP_DIR/$ASSET" | tar -x -C "$TMP_DIR"
    [ -d "$TMP_DIR/$ARCHIVE_ROOT" ] \
        || die "归档中没有顶层目录 $ARCHIVE_ROOT（资产命名契约被破坏？）"
    rm -rf "$OUT"
    mv "$TMP_DIR/$ARCHIVE_ROOT" "$OUT"
    printf '%s\n' "$SHA" > "$OUT/.gtk-cross-sha256"
    rm -rf "$TMP_DIR"
    TMP_DIR=
    log "已解包：$OUT"
fi

# --- 生成环境 ---------------------------------------------------------------
# pkg-config 的分隔符取决于**运行 pkgconf 的宿主**，而不是目标平台：
# Windows 宿主的 pkgconf 是原生程序（必须用 ';'），Linux 宿主即使消费
# Windows sysroot（linux-mingw-x64）用的也是原生 pkgconf（用 ':'）。
case "$HOST_OS" in
    windows) SEP=';' ;;
    *)       SEP=':' ;;
esac

# 给原生 pkgconf 的路径形式：Windows 宿主用 C:/...；其它宿主用 POSIX 路径。
S_PKG=$OUT
if [ "$HOST_OS" = windows ] && command -v cygpath >/dev/null 2>&1; then
    S_PKG=$(cygpath -m "$OUT")
fi

CROSSED=0
[ "$TARGET_OS" != "$HOST_OS" ] && CROSSED=1
if [ "$TARGET_OS" = linux ] && [ -n "$TARGET_ARCH" ] && [ "$TARGET_ARCH" != "$HOST_ARCH" ]; then
    CROSSED=1
fi

PKG_LIBDIR="$S_PKG/lib/pkgconfig${SEP}$S_PKG/share/pkgconfig"

{
    echo "# generated by gtk-cross scripts/fetch-sysroot.sh"
    echo "export GTK_CROSS_SYSROOT='$OUT'"
    echo "export GTK_CROSS_TARGET='$RESOLVED'"
    echo "export GTK_CROSS_TARGET_OS='$TARGET_OS'"
    echo "export GTK_CROSS_VERSION='$TAG'"
    echo "export GTK_CROSS_ASSET='$ASSET'"
    echo "export GTK_CROSS_SHA256='$SHA'"
    echo "export GTK_CROSS_ARCHIVE_ROOT='$ARCHIVE_ROOT'"
    echo "export GTK_CROSS_ENV_FILE='$ENV_FILE'"
    echo "export GTK_CROSS_BIN='$OUT/bin'"
    echo "export PKG_CONFIG_LIBDIR='$PKG_LIBDIR'"
    echo "export PKG_CONFIG_PATH=''"
    if [ "$CROSSED" -eq 1 ]; then
        echo "export PKG_CONFIG_ALLOW_CROSS='1'"
    fi
    # 运行期库路径只在"目标 == 宿主"时有意义：cross 产物不能在构建机执行，
    # 把它加进 LD_LIBRARY_PATH 反而会让宿主工具误加载异架构库。
    if [ "$TARGET_OS" = linux ] && [ "$CROSSED" -eq 0 ]; then
        printf "export LD_LIBRARY_PATH='%s/lib'\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}\n" "$OUT"
    elif [ "$TARGET_OS" = windows ] && [ "$HOST_OS" = windows ]; then
        printf "export PATH='%s/bin'\${PATH:+:\$PATH}\n" "$OUT"
    fi
} > "$ENV_FILE"

# --- GitHub Actions 集成（可选） --------------------------------------------
NATIVE_SYSROOT=$OUT
NATIVE_BIN="$OUT/bin"
if [ -n "${RUNNER_OS:-}" ] && [ "$RUNNER_OS" = Windows ] \
    && command -v cygpath >/dev/null 2>&1; then
    NATIVE_SYSROOT=$(cygpath -w "$OUT")
    NATIVE_BIN=$(cygpath -w "$OUT/bin")
fi

if [ -n "$GITHUB_ENV_FILE" ]; then
    {
        echo "GTK_CROSS_SYSROOT=$NATIVE_SYSROOT"
        echo "GTK_CROSS_TARGET=$RESOLVED"
        echo "GTK_CROSS_TARGET_OS=$TARGET_OS"
        echo "GTK_CROSS_VERSION=$TAG"
        echo "GTK_CROSS_ASSET=$ASSET"
        echo "GTK_CROSS_SHA256=$SHA"
        echo "GTK_CROSS_ENV_FILE=$ENV_FILE"
        echo "PKG_CONFIG_LIBDIR=$PKG_LIBDIR"
        echo "PKG_CONFIG_PATH="
        if [ "$CROSSED" -eq 1 ]; then
            echo "PKG_CONFIG_ALLOW_CROSS=1"
        fi
        if [ "$TARGET_OS" = linux ] && [ "$CROSSED" -eq 0 ]; then
            echo "LD_LIBRARY_PATH=$OUT/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
        fi
    } >> "$GITHUB_ENV_FILE"
fi

if [ -n "$GITHUB_PATH_FILE" ]; then
    # 显式给了路径就保证文件存在（runner 的 GITHUB_PATH 本来就在；touch 不截断）。
    touch "$GITHUB_PATH_FILE"
    # 只有 Windows 宿主消费 Windows sysroot 时 bin/ 才可用（原生 DLL 搜索）；
    # linux-mingw-x64 的 bin/ 是 PE 文件，在 Linux 构建机上加 PATH 没有意义。
    if [ "$TARGET_OS" = windows ] && [ "$HOST_OS" = windows ]; then
        echo "$NATIVE_BIN" >> "$GITHUB_PATH_FILE"
    fi
fi

if [ -n "$GITHUB_OUTPUT_FILE" ]; then
    {
        echo "sysroot=$NATIVE_SYSROOT"
        echo "version=$TAG"
        echo "asset=$ASSET"
        echo "sha256=$SHA"
        echo "archive_root=$ARCHIVE_ROOT"
        echo "env_file=$ENV_FILE"
        echo "pkg_config_libdir=$PKG_LIBDIR"
    } >> "$GITHUB_OUTPUT_FILE"
fi

log "sysroot: $OUT"
log "env    : $ENV_FILE"
