#!/usr/bin/env bash
# =============================================================================
# 采集 calibre 在目标桌面系统上缺少的私有运行库
#
# 背景：官方 calibre tar.xz 已自带 Qt6 / Python 等大部分依赖，但在 Ubuntu 20.04
#       （麒麟 V10 SP1 血脉）上仍缺少 libxcb-cursor0、libxcb-xinerama0 等系统库。
#       目标机完全离线、且不允许安装/升级系统包，因此这些库必须随 deb 内置。
#
# 做法：在“与目标同源的构建机”上用 ldd 反查缺失 soname，按 Debian 包名规律
#       （libxcb-cursor.so.0 → libxcb-cursor0 / libxkbcommon-x11-0 等）下载解包，
#       只拷贝 .so 文件到输出目录（只会变成 /opt/calibre/lib 下的私有库文件，
#       不会安装到系统，也不会改动任何已装包）。
#
# 必须在与目标机同源的 arm64 环境执行：
#   - ubuntu:20.04 (arm64) 容器，或
#   - ghcr.io/distrotwin/kylin 的 v10sp1 档位容器
#
# 用法：
#   bash scripts/collect-private-libs.sh --root build/calibre --out build/private-libs
#
# 参数：
#   --root DIR   calibre tar.xz 解压后的目录（应包含 lib/ 与主程序）
#   --out DIR    私有库输出目录（由 build-deb.sh 的 --libs-dir 接收）
# =============================================================================
set -euo pipefail

ROOT=""
OUT=""
MAX_ROUNDS=5
WORK_DIR=""

# 黑名单：这些库要么是 glibc（红线，绝不能打包），要么由目标机桌面环境/
# 显卡驱动提供（打包会与系统显示栈冲突）。缺失时只提示，不打包。
BLACKLIST_RE='^(libc\.so|libm\.so|libdl\.so|libpthread\.so|librt\.so|libresolv\.so|libutil\.so|libnsl\.so|libanl\.so|libBrokenLocale\.so|libthread_db\.so|ld-linux.*|libstdc\+\+\.so|libgcc_s\.so|libGL\.so|libGLX\.so|libGLdispatch\.so|libOpenGL\.so|libEGL\.so|libGLESv[0-9]\.so|libgbm\.so|libdrm\.so|libglapi\.so|libvulkan\.so|libX11\.so|libX11-xcb\.so|libxcb\.so|libXext\.so|libXrender\.so|libXi\.so|libXrandr\.so|libXcursor\.so|libXfixes\.so|libXinerama\.so|libXcomposite\.so|libXdamage\.so|libXss\.so|libXtst\.so|libXau\.so|libXdmcp\.so|libSM\.so|libICE\.so|libwayland.*|libfontconfig\.so|libfreetype\.so|libharfbuzz\.so|libpixman\.so|libpng[0-9]*\.so|libjpeg\.so|libtiff\.so|libwebp.*\.so|libxml2\.so|libexpat\.so|libffi\.so|libglib-2\.0\.so|libgobject-2\.0\.so|libgio-2\.0\.so|libgmodule-2\.0\.so|libgthread-2\.0\.so|libpcre2?-8\.so|libgtk.*|libgdk.*|libpango.*|libcairo.*|libatk.*|libgdk_pixbuf.*|libz\.so|libbz2\.so|liblzma\.so|libzstd\.so|liblz4\.so|libdbus-1\.so|libsystemd\.so|libudev\.so|libpam.*|libselinux\.so)'

## log：输出绿色进度日志
log() {
    printf '\033[1;32m[libs]\033[0m %s\n' "$*"
}

## warn：输出黄色警告
warn() {
    printf '\033[1;33m[libs]\033[0m %s\n' "$*" >&2
}

## die：输出错误并退出
## 参数：$1 错误信息
die() {
    printf '\033[1;31m[libs]\033[0m %s\n' "$*" >&2
    exit 1
}

## usage：打印用法
usage() {
    sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
}

## cleanup：退出时清理临时目录
cleanup() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT

## parse_args：解析命令行参数
## 参数：$@ 命令行参数
## 返回：无（结果写入 ROOT / OUT）
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --root) ROOT="${2:-}"; shift 2 ;;
            --out) OUT="${2:-}"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *) die "未知参数：$1" ;;
        esac
    done
    if [ -z "$ROOT" ] || [ -z "$OUT" ]; then
        usage
        die "必须同时指定 --root 与 --out"
    fi
    [ -d "$ROOT/lib" ] || die "目录 $ROOT/lib 不存在，请确认传入的是解压后的 calibre 目录"
}

## prepare_apt：配置构建机的 apt（超时 + 允许过期索引），并安装采集所需工具
## 参数：无
## 返回：无
prepare_apt() {
    export DEBIAN_FRONTEND=noninteractive
    cat > /etc/apt/apt.conf.d/99calibre-collect.conf <<'EOF'
Acquire::http::Timeout "30";
Acquire::https::Timeout "30";
Acquire::Check-Valid-Until "false";
Acquire::Retries "3";
EOF
    log "更新 apt 索引并安装采集工具（仅构建机，目标机不需要）"
    timeout 600 apt-get update -qq >/dev/null
    timeout 600 apt-get install -y -qq --no-install-recommends file binutils dpkg-dev >/dev/null
    log "工具就绪"
}

## list_elfs：列出 calibre 内需要检查依赖的文件（顶层程序 + lib 下共享库/插件）
## 参数：无
## 返回：逐行输出文件路径（非 ELF 文件由 ldd 自动跳过，无需预判）
list_elfs() {
    find "$ROOT" -maxdepth 1 -type f -perm -u+x
    find "$ROOT/lib" -type f \( -name '*.so' -o -name '*.so.*' \)
}

## scan_raw_missing：并行扫描文件列表里全部“not found”的 soname
## 参数：$1 文件列表（每行一个路径）
## 返回：逐行输出缺失 soname（可能重复，调用方负责去重）
scan_raw_missing() {
    local file="$1"
    if [ ! -s "$file" ]; then
        return 0
    fi
    # xargs 并行执行 ldd；单个文件失败（非动态库）不影响整体结果
    xargs -a "$file" -d '\n' -P "$(nproc)" -n 1 \
        env LD_LIBRARY_PATH="$OUT" ldd 2>/dev/null |
        awk '/not found/{print $1}' || true
    return 0
}

## split_missing：把原始缺失列表按黑名单分成“需内置”和“系统提供”两份文件
## 参数：$1 原始缺失文件，$2 需内置输出文件，$3 黑名单输出文件
## 返回：无
split_missing() {
    local raw="$1" keep="$2" skip="$3" soname
    : > "$keep"
    : > "$skip"
    while IFS= read -r soname; do
        if [ -z "$soname" ]; then
            continue
        fi
        if [[ "$soname" =~ $BLACKLIST_RE ]]; then
            printf '%s\n' "$soname" >> "$skip"
        else
            printf '%s\n' "$soname" >> "$keep"
        fi
    done < <(sort -u "$raw")
}

## candidate_packages：按 Debian 包名规律，由 soname 推算可能的软件包名
## 参数：$1 soname（如 libxcb-cursor.so.0）
## 返回：逐行输出候选包名（按可能性排序，如 libxcb-cursor0 / libxcb-cursor-0 / libxcb-cursor）
candidate_packages() {
    local soname="$1" base major
    base="${soname%%.so.*}"
    major="${soname##*.so.}"
    printf '%s\n' "${base}${major}" "${base}-${major}" "$base"
}

## fetch_package：下载并解包指定 apt 包（只解到临时目录，不安装）
## 参数：$1 包名
## 返回：0=成功，1=失败
fetch_package() {
    local pkg="$1" debfile
    if ! apt-cache show "$pkg" >/dev/null 2>&1; then
        return 1
    fi
    mkdir -p "$WORK_DIR/pkg" "$WORK_DIR/extract/$pkg"
    # 重复轮次可能命中同一个包，先清掉旧 deb 再下载
    rm -f "$WORK_DIR/pkg/${pkg}_"*.deb
    if ! ( cd "$WORK_DIR/pkg" && timeout 180 apt-get download "$pkg" >/dev/null 2>&1 ); then
        return 1
    fi
    debfile="$(find "$WORK_DIR/pkg" -maxdepth 1 -name "${pkg}_*.deb" -print -quit)"
    if [ -z "$debfile" ]; then
        return 1
    fi
    dpkg-deb -x "$debfile" "$WORK_DIR/extract/$pkg"
    return 0
}

## copy_soname：下载提供指定 soname 的 apt 包，解包后把库文件（含软链接链）拷到输出目录
## 参数：$1 缺失的 soname（如 libxcb-cursor.so.0）
## 返回：0=成功复制，1=未找到
copy_soname() {
    local soname="$1"
    local pkg found real
    local -a candidates=()

    mapfile -t candidates < <(candidate_packages "$soname")
    for pkg in "${candidates[@]}"; do
        if ! fetch_package "$pkg"; then
            continue
        fi
        found="$(find "$WORK_DIR/extract/$pkg" -name "$soname" -print -quit)"
        if [ -z "$found" ]; then
            continue
        fi
        cp -a "$found" "$OUT/"
        real="$(readlink -f "$found")"
        if [ "$real" != "$found" ] && [ -f "$real" ]; then
            cp -a "$real" "$OUT/"
        fi
        log "已内置 $soname （来源包：$pkg）"
        return 0
    done

    warn "未能为 $soname 找到可下载的 apt 包（候选：${candidates[*]}）"
    return 1
}

## check_glibc_baseline：校验内置库要求的最高 GLIBC 符号版本不超过目标基线
## 参数：$1 目标 glibc 版本，如 2.31
## 返回：无，超基线时退出
check_glibc_baseline() {
    local baseline="$1"
    local f max
    for f in "$OUT"/*; do
        if [ ! -f "$f" ]; then
            continue
        fi
        case "$(file -b "$f" 2>/dev/null || true)" in
            *ELF*) ;;
            *) continue ;;
        esac
        max="$(objdump -T "$f" 2>/dev/null | grep -oE 'GLIBC_[0-9]+\.[0-9]+' |
            sed 's/GLIBC_//' | sort -uV | tail -1)"
        if [ -n "$max" ] && [ "$(printf '%s\n%s\n' "$baseline" "$max" | sort -V | tail -1)" != "$baseline" ]; then
            die "$(basename "$f") 需要 GLIBC_$max，高于目标基线 GLIBC_$baseline"
        fi
    done
    log "内置库的 glibc 符号版本均不超过 $baseline"
}

## main：采集主流程
## 参数：$@ 命令行参数
## 返回：无
main() {
    parse_args "$@"
    # 统一成绝对路径，避免 LD_LIBRARY_PATH 在子进程里按相对路径解析出错
    ROOT="$(CDPATH= cd -- "$ROOT" && pwd)"
    mkdir -p "$OUT"
    OUT="$(CDPATH= cd -- "$OUT" && pwd)"
    WORK_DIR="$(mktemp -d)"

    prepare_apt

    list_elfs > "$WORK_DIR/elfs"
    log "开始检查 $(wc -l < "$WORK_DIR/elfs" | tr -d ' ') 个文件的运行库依赖"

    # 第一轮扫 calibre 全部文件；之后每轮只扫上一轮新内置的库，避免重复全量扫描
    cp "$WORK_DIR/elfs" "$WORK_DIR/pending"
    local round=0 count soname name
    while [ "$round" -lt "$MAX_ROUNDS" ] && [ -s "$WORK_DIR/pending" ]; do
        round=$((round + 1))
        log "第 $round 轮：扫描 $(wc -l < "$WORK_DIR/pending" | tr -d ' ') 个文件"
        scan_raw_missing "$WORK_DIR/pending" > "$WORK_DIR/raw"
        split_missing "$WORK_DIR/raw" "$WORK_DIR/missing" "$WORK_DIR/blacklisted.new"
        cat "$WORK_DIR/blacklisted.new" >> "$WORK_DIR/blacklisted"

        count="$(wc -l < "$WORK_DIR/missing" | tr -d ' ')"
        if [ "$count" -eq 0 ]; then
            log "依赖已收敛"
            break
        fi
        log "待补齐 $count 个库：$(tr '\n' ' ' < "$WORK_DIR/missing")"

        ls -1 "$OUT" > "$WORK_DIR/before"
        while IFS= read -r soname; do
            copy_soname "$soname" || true
        done < "$WORK_DIR/missing"
        ls -1 "$OUT" > "$WORK_DIR/after"

        : > "$WORK_DIR/pending"
        while IFS= read -r name; do
            printf '%s\n' "$OUT/$name" >> "$WORK_DIR/pending"
        done < <(comm -13 "$WORK_DIR/before" "$WORK_DIR/after")
    done

    # 最终全量复核：内置库 + calibre 全部文件，必须零缺失
    log "最终复核全部依赖"
    { cat "$WORK_DIR/elfs"; find "$OUT" -maxdepth 1 -type f; } | sort -u > "$WORK_DIR/final_list"
    scan_raw_missing "$WORK_DIR/final_list" > "$WORK_DIR/raw_final"
    split_missing "$WORK_DIR/raw_final" "$WORK_DIR/missing_final" "$WORK_DIR/blacklisted.new"
    cat "$WORK_DIR/blacklisted.new" >> "$WORK_DIR/blacklisted"
    if [ -s "$WORK_DIR/missing_final" ]; then
        die "仍有无法内置的依赖：$(tr '\n' ' ' < "$WORK_DIR/missing_final")"
    fi

    check_glibc_baseline "2.31"

    local skipped
    skipped="$(sort -u "$WORK_DIR/blacklisted" | tr '\n' ' ')"
    if [ -n "${skipped// /}" ]; then
        log "以下库由目标机桌面环境/显卡驱动提供，未打包：$skipped"
    fi
    log "采集完成，共内置 $(ls -1 "$OUT" | wc -l) 个文件，输出目录：$OUT"
}

main "$@"
