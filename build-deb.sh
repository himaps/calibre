#!/usr/bin/env bash
# =============================================================================
# calibre tar.xz → deb 离线安装包构建脚本
# 目标平台：银河麒麟桌面 V10 SP1 aarch64（glibc 2.31，Ubuntu 20.04 血脉）
#
# 三条硬约束：
#   1. 完全离线：额外运行库内置到 /opt/calibre/lib，安装时不需要 apt / 网络；
#   2. 不碰系统：postinst 不调用 apt / dpkg，不安装也不升级任何系统包；
#   3. 可回退：dpkg -r calibre 之后系统状态与安装前一致。
#
# 用法（在 Linux arm64 / ubuntu:20.04 容器中执行）：
#   bash scripts/collect-private-libs.sh --root build/calibre --out build/private-libs
#   bash build-deb.sh --txz calibre-7.12.0-arm64.txz --libs-dir build/private-libs
#
# 参数：
#   --txz FILE        官方自包含 tar.xz（必填）
#   --libs-dir DIR    collect-private-libs.sh 产出的私有库目录（强烈建议提供）
#   --version VER     版本号（默认从文件名推断）
#   --arch ARCH       架构（默认从文件名推断：arm64 / amd64）
#   --out DIR         输出目录（默认 dist）
#   --maintainer STR  包维护者信息
#
# 产物：dist/calibre_<版本>_<架构>.deb
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PKG_NAME="calibre"
WRAPPER_REL="usr/share/calibre-deb/wrapper.sh.in"
# 需要强制使用 xcb 平台插件（通过 XWayland 运行）的图形程序
GUI_PROGRAMS="calibre ebook-viewer ebook-edit lrfviewer"
# 以软链接方式暴露到 /usr/bin 的命令行工具（目标文件存在才创建）
CLI_PROGRAMS="calibre-debug calibre-customize calibre-smtp calibre-complete ebook-convert ebook-meta ebook-polish litconvert lrf2lrs lrs2lrf pdfmanipulate calibre-server"

TXZ_PATH=""
ROOT=""
LIBS_DIR=""
VERSION=""
ARCH=""
OUT_DIR="dist"
MAINTAINER="${MAINTAINER:-Calibre Offline Packager <packager@localhost>}"
WORK_DIR=""
DEB_ROOT=""
OUT_DEB=""

## log：输出绿色进度日志
log() {
    printf '\033[1;32m[build]\033[0m %s\n' "$*"
}

## warn：输出黄色警告
warn() {
    printf '\033[1;33m[build]\033[0m %s\n' "$*" >&2
}

## die：输出错误并退出
## 参数：$1 错误信息
die() {
    printf '\033[1;31m[build]\033[0m %s\n' "$*" >&2
    exit 1
}

## usage：打印用法
usage() {
    sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
}

## cleanup：退出时清理临时构建目录
cleanup() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT

## parse_args：解析命令行参数
## 参数：$@ 命令行参数
## 返回：无（结果写入全局变量）
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --txz) TXZ_PATH="${2:-}"; shift 2 ;;
            --root) ROOT="${2:-}"; shift 2 ;;
            --libs-dir) LIBS_DIR="${2:-}"; shift 2 ;;
            --version) VERSION="${2:-}"; shift 2 ;;
            --arch) ARCH="${2:-}"; shift 2 ;;
            --out) OUT_DIR="${2:-}"; shift 2 ;;
            --maintainer) MAINTAINER="${2:-}"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *) die "未知参数：$1" ;;
        esac
    done
    if [ -z "$TXZ_PATH" ] && [ -z "$ROOT" ]; then
        usage
        die "必须用 --txz 指定官方 tar.xz，或用 --root 指定已构建好的目录树"
    fi
    [ -z "$TXZ_PATH" ] || [ -f "$TXZ_PATH" ] || die "文件不存在：$TXZ_PATH"
    [ -z "$ROOT" ] || [ -d "$ROOT" ] || die "目录不存在：$ROOT"
    command -v dpkg-deb >/dev/null 2>&1 || die "未找到 dpkg-deb，请在 Debian/Ubuntu 环境执行"
    command -v tar >/dev/null 2>&1 || die "未找到 tar"
}

## normalize_arch：把多种架构写法统一成 deb 架构名
## 参数：$1 原始架构字符串（aarch64 / x86_64 / arm64 / amd64）
## 返回：标准 deb 架构名（arm64 / amd64）
normalize_arch() {
    case "$1" in
        aarch64|arm64) printf 'arm64' ;;
        x86_64|amd64) printf 'amd64' ;;
        *) printf '%s' "$1" ;;
    esac
}

## resolve_version_arch：从 tar.xz 文件名推断版本与架构（命令行参数优先）
## 参数：无
## 返回：无（写入 VERSION / ARCH）
resolve_version_arch() {
    local base arch_raw
    if [ -n "$TXZ_PATH" ]; then
        base="$(basename "$TXZ_PATH")"
        if [ -z "$VERSION" ]; then
            VERSION="$(printf '%s' "$base" | sed -n 's/^calibre-\([0-9][0-9.]*\)-.*\.txz$/\1/p')"
        fi
        if [ -z "$ARCH" ]; then
            arch_raw="$(printf '%s' "$base" | sed -n 's/^calibre-[0-9][0-9.]*-\(.*\)\.txz$/\1/p')"
            if [ -n "$arch_raw" ]; then
                ARCH="$(normalize_arch "$arch_raw")"
            fi
        fi
    fi
    [ -n "$VERSION" ] || die "无法推断版本（--root 模式请用 --version 指定）"
    [ -n "$ARCH" ] || die "无法推断架构（--root 模式请用 --arch 指定）"
    log "版本=$VERSION 架构=$ARCH 输出目录=$OUT_DIR"
}

## stage_root：解压 txz 到临时 deb-root/opt/calibre
## 参数：无
## 返回：无（写入 DEB_ROOT）
stage_root() {
    WORK_DIR="$(mktemp -d)"
    DEB_ROOT="$WORK_DIR/deb-root"
    mkdir -p "$DEB_ROOT/DEBIAN"
    if [ -n "$ROOT" ]; then
        log "使用已构建目录树：$ROOT"
        cp -a "$ROOT"/. "$DEB_ROOT/"
    else
        mkdir -p "$DEB_ROOT/opt/calibre"
        log "解压 $(basename "$TXZ_PATH")"
        tar -xf "$TXZ_PATH" -C "$DEB_ROOT/opt/calibre"
    fi
    if [ ! -x "$DEB_ROOT/opt/calibre/bin/calibre" ] && [ ! -x "$DEB_ROOT/opt/calibre/calibre" ]; then
        die "目录树异常：未找到 /opt/calibre/calibre 或 /opt/calibre/bin/calibre"
    fi
    chmod 0755 "$DEB_ROOT/opt/calibre" 2>/dev/null || true
}

## install_private_libs：把私有运行库放进 calibre 自带的私有库目录
## 参数：无（使用全局 LIBS_DIR）
## 返回：无
install_private_libs() {
    local lib_dir="$DEB_ROOT/opt/calibre/lib"
    local src name count=0
    if [ -z "$LIBS_DIR" ]; then
        warn "未指定 --libs-dir：包内不含额外运行库，目标机若缺 libxcb-cursor0 等将无法启动图形界面"
        return 0
    fi
    [ -d "$LIBS_DIR" ] || die "私有库目录不存在：$LIBS_DIR"
    mkdir -p "$lib_dir"
    for src in "$LIBS_DIR"/*; do
        if [ ! -e "$src" ]; then
            continue
        fi
        name="$(basename "$src")"
        if [ -e "$lib_dir/$name" ]; then
            warn "calibre 已自带 $name，跳过以免覆盖"
            continue
        fi
        cp -a "$src" "$lib_dir/"
        count=$((count + 1))
    done
    log "已内置 $count 个私有运行库文件到 /opt/calibre/lib"
}

## write_control：按模板生成 DEBIAN/control
## 参数：无
## 返回：无
write_control() {
    local size_kb
    size_kb="$(du -sk "$DEB_ROOT/opt/calibre" | cut -f1)"
    sed -e "s|@VERSION@|$VERSION|g" \
        -e "s|@ARCH@|$ARCH|g" \
        -e "s|@INSTALLED_SIZE@|$size_kb|g" \
        -e "s|@MAINTAINER@|$MAINTAINER|g" \
        "$SCRIPT_DIR/debian/control.in" > "$DEB_ROOT/DEBIAN/control"
    chmod 0644 "$DEB_ROOT/DEBIAN/control"
}

## install_maintainer_scripts：安装维护脚本并设置权限
## 参数：无
## 返回：无
install_maintainer_scripts() {
    local f
    for f in postinst prerm postrm; do
        [ -f "$SCRIPT_DIR/debian/$f" ] || die "缺少维护脚本：debian/$f"
        install -m 0755 "$SCRIPT_DIR/debian/$f" "$DEB_ROOT/DEBIAN/$f"
    done
}

## write_bin_entries：生成 /usr/bin 下的包装脚本与命令行软链接
## 参数：无
## 返回：无
write_bin_entries() {
    local name f bin_dir="$DEB_ROOT/usr/bin"
    mkdir -p "$bin_dir" "$DEB_ROOT/$(dirname "$WRAPPER_REL")"
    install -m 0644 "$SCRIPT_DIR/debian/wrapper.sh.in" "$DEB_ROOT/$WRAPPER_REL"

    # 源码构建布局：入口都在 /opt/calibre/bin/ 下（已是设置好环境的 wrapper）。
    # 遍历 bin/ 自动生成 /usr/bin 入口：图形程序用包装脚本（强制 xcb），其余软链接。
    [ -d "$DEB_ROOT/opt/calibre/bin" ] || { warn "/opt/calibre/bin 不存在，跳过 /usr/bin 入口"; return 0; }
    for f in "$DEB_ROOT/opt/calibre/bin"/*; do
        [ -e "$f" ] || continue
        name="$(basename "$f")"
        case "$name" in
            python3|python3.9|python3-config|calibre-uninstall|*.*) continue ;;
        esac
        case " $GUI_PROGRAMS " in
            *" $name "*)
                sed "s|@NAME@|$name|g" "$DEB_ROOT/$WRAPPER_REL" > "$bin_dir/$name"
                chmod 0755 "$bin_dir/$name"
                ;;
            *)
                ln -sfn "/opt/calibre/bin/$name" "$bin_dir/$name"
                ;;
        esac
    done
}

## build_package：调用 dpkg-deb 产出安装包
## 参数：无
## 返回：无（写入 OUT_DEB）
build_package() {
    mkdir -p "$OUT_DIR"
    OUT_DEB="$OUT_DIR/${PKG_NAME}_${VERSION}_${ARCH}.deb"
    log "打包 $OUT_DEB"
    local help_out
    help_out="$(dpkg-deb --help 2>&1 || true)"
    if [[ "$help_out" == *"--root-owner-group"* ]]; then
        dpkg-deb --build --root-owner-group "$DEB_ROOT" "$OUT_DEB" >/dev/null
    elif command -v fakeroot >/dev/null 2>&1; then
        fakeroot dpkg-deb --build "$DEB_ROOT" "$OUT_DEB" >/dev/null
    else
        dpkg-deb --build "$DEB_ROOT" "$OUT_DEB" >/dev/null
    fi
    [ -f "$OUT_DEB" ] || die "打包失败"
}

## self_check：构建后自检，确认应用本体、维护脚本与内置库都在包里
## 参数：无
## 返回：无
self_check() {
    local listing lib_count
    listing="$(dpkg-deb -c "$OUT_DEB")"
    case "$listing" in
        *"./opt/calibre/bin/calibre"*) ;;
        *"./opt/calibre/calibre"*) ;;
        *) die "自检失败：包内缺少 /opt/calibre/bin/calibre（疑似构建不完整）" ;;
    esac
    case "$listing" in
        *"./usr/share/calibre-deb/wrapper.sh.in"*) ;;
        *) die "自检失败：包内缺少包装脚本模板" ;;
    esac
    lib_count="$(printf '%s\n' "$listing" | awk '/\.\/opt\/calibre\/lib\//{n++} END{print n+0}')"
    if [ "$lib_count" -eq 0 ]; then
        die "自检失败：包内没有 /opt/calibre/lib 内容"
    fi
    log "自检通过：lib 文件 $lib_count 个，包大小 $(du -h "$OUT_DEB" | cut -f1)"
}

## report：打印产物信息与离线安装说明
## 参数：无
## 返回：无
report() {
    dpkg-deb -I "$OUT_DEB"
    log "SHA256: $(sha256sum "$OUT_DEB" | cut -d' ' -f1)"
    log "产物：$OUT_DEB"
    printf '\n离线安装（目标机无需联网、无需任何依赖安装）：\n'
    printf '  sudo dpkg -i %s\n' "$(basename "$OUT_DEB")"
    printf '  calibre --version\n\n'
}

## main：构建主流程
## 参数：$@ 命令行参数
## 返回：无
main() {
    parse_args "$@"
    resolve_version_arch
    stage_root
    install_private_libs
    write_control
    install_maintainer_scripts
    write_bin_entries
    build_package
    self_check
    report
}

main "$@"
