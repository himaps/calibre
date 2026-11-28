#!/usr/bin/env bash
# =============================================================================
# 把「源码构建并安装到 /opt/calibre 的 calibre」打包成自包含运行时树
#
# 背景：setup.py install 出来的 /opt/calibre 只含 calibre 本体（bin 脚本 +
#       lib/calibre 包与 C 扩展 + share 资源），其 bin 脚本的 shebang 是
#       #!/usr/bin/env python3，直接依赖构建机的系统 python3.9 / PyQt5 / Qt5。
#       目标机（麒麟 V10 SP1）是 python3.8 + Qt5.12，无法直接运行。
#
# 做法：在构建机（与目标同源的 glibc 2.31 基线）上把运行时闭包整体收进
#       /opt/calibre，使其不依赖目标机的 python / Qt / PyQt：
#         1) python3.9 解释器 + 标准库 /usr/lib/python3.9
#         2) 全部三方模块 /usr/lib/python3/dist-packages（含 PyQt5、sip 等）
#         3) Qt5 插件目录 /usr/lib/*/qt5/plugins（含 xcb 平台插件）
#         4) 所有 ELF 的原生库闭包（递归 ldd），剔除黑名单（glibc 族 / 显示栈 /
#            系统必然存在的基础库，由目标机提供）
#       并为每个入口生成 shell wrapper：在启动 python 前导出
#       LD_LIBRARY_PATH / PYTHONPATH / QT_PLUGIN_PATH（python 启动后再改
#       LD_LIBRARY_PATH 对动态链接无效，必须由 shell 提前设置）。
#
# 产物：$OUT/opt/calibre/...（可直接作为 deb 的 /opt/calibre 内容）
#       以及 $OUT/usr/share/{applications,icons}（自定义图标与桌面入口，
#       由 debian/icons/calibre.png 确定性生成，不依赖构建机的 xdg 工具）
#
# 用法：
#   bash scripts/bundle-runtime.sh --prefix /opt/calibre --out /tmp/bundle
#
# 参数：
#   --prefix DIR   setup.py install 安装到的真实前缀（默认 /opt/calibre）
#   --out DIR      输出根目录（会生成 opt/calibre 与 usr/share 子树）
#   --baseline VER 目标 glibc 基线，用于符号版本门禁（默认 2.31）
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PREFIX="/opt/calibre"
OUT=""
BASELINE="2.31"
WORK_DIR=""

# 黑名单：这些库不打包，由目标机系统/桌面环境/显卡驱动提供。
# 与 collect-private-libs.sh 的差异：
#   1) 主动打包 libstdc++/libgcc_s（避免目标机版本偏低的 ABI 缺口）；
#   2) 文字/图像栈（harfbuzz / freetype / fontconfig / png / jpeg / webp / expat /
#      brotli）也打包：它们被 QtGui 直接链接，依赖目标机版本就可能缺库或 ABI 不匹配
#      （曾出现 libharfbuzz.so.0 not found 导致 QApplication 导入失败）；
#   3) 仍不打包 libX11 / libxcb 核心与 GPU 驱动库：避免与系统显卡驱动各自加载一份
#      Xlib 导致全局状态重复（AppImage 常见崩溃源），这些目标桌面必然自带。
BLACKLIST_RE='^(libc\.so|libm\.so|libdl\.so|libpthread\.so|librt\.so|libresolv\.so|libutil\.so|libnsl\.so|libanl\.so|libBrokenLocale\.so|libthread_db\.so|ld-linux.*|libGL\.so|libGLX\.so|libGLdispatch\.so|libOpenGL\.so|libEGL\.so|libGLESv[0-9]\.so|libgbm\.so|libdrm\.so|libglapi\.so|libvulkan\.so|libX11\.so|libX11-xcb\.so|libxcb\.so|libXext\.so|libXrender\.so|libXi\.so|libXrandr\.so|libXcursor\.so|libXfixes\.so|libXinerama\.so|libXcomposite\.so|libXdamage\.so|libXss\.so|libXtst\.so|libXau\.so|libXdmcp\.so|libSM\.so|libICE\.so|libwayland.*|libpixman\.so|libxml2\.so|libffi\.so|libglib-2\.0\.so|libgobject-2\.0\.so|libgio-2\.0\.so|libgmodule-2\.0\.so|libgthread-2\.0\.so|libpcre2?-8\.so|libgtk.*|libgdk.*|libpango.*|libcairo.*|libatk.*|libgdk_pixbuf.*|libz\.so|libbz2\.so|liblzma\.so|libzstd\.so|liblz4\.so|libdbus-1\.so|libsystemd\.so|libudev\.so|libpam.*|libselinux\.so|libnspr4\.so|libnss3\.so|libnssutil3\.so|libsmime3\.so|libplc4\.so|libplds4\.so|libexslt\.so|libgssapi_krb5\.so|libkrb5.*\.so|libk5crypto\.so|libcom_err\.so|libkeyutils\.so)'

## log：输出绿色进度日志
log() { printf '\033[1;32m[bundle]\033[0m %s\n' "$*"; }
## warn：输出黄色警告
warn() { printf '\033[1;33m[bundle]\033[0m %s\n' "$*" >&2; }
## die：输出错误并退出；参数：$1 错误信息
die() { printf '\033[1;31m[bundle]\033[0m %s\n' "$*" >&2; exit 1; }

## usage：打印用法
usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; }

## cleanup：退出时清理临时目录
cleanup() { [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ] && rm -rf "$WORK_DIR"; }
trap cleanup EXIT

## parse_args：解析参数；参数：$@；返回：无（写入全局）
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --prefix) PREFIX="${2:-}"; shift 2 ;;
            --out) OUT="${2:-}"; shift 2 ;;
            --baseline) BASELINE="${2:-}"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *) die "未知参数：$1" ;;
        esac
    done
    [ -n "$OUT" ] || { usage; die "必须用 --out 指定输出目录"; }
    [ -d "$PREFIX/bin" ] || die "前缀目录不像是 calibre 安装：$PREFIX/bin 不存在"
    command -v ldd >/dev/null 2>&1 || die "未找到 ldd"
    command -v readelf >/dev/null 2>&1 || die "未找到 readelf（binutils）"
}

## is_blacklisted：判断 soname 是否在黑名单；参数：$1 soname；返回：0=命中
is_blacklisted() { [[ "$1" =~ $BLACKLIST_RE ]]; }

## list_bundle_elfs：列出 bundle 内所有需要扫描依赖的 ELF 文件
## 参数：无；返回：逐行输出绝对路径
list_bundle_elfs() {
    find "$B" -type f \( -perm -u+x -o -name '*.so' -o -name '*.so.*' \) \
        -exec sh -c 'for f; do file -b "$f" 2>/dev/null | grep -q ELF && echo "$f"; done' _ {} +
}

## resolved_deps：输出某 ELF 在当前 LD_LIBRARY_PATH 下已解析到的依赖（绝对路径）
## 参数：$1 ELF 路径；返回：逐行输出已解析的依赖文件绝对路径（每行一个）
resolved_deps() {
    LD_LIBRARY_PATH="$B/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ldd "$1" 2>/dev/null |
        awk '/=> \// {print $3}'
}

## copy_lib：把一个原生库（含符号链接链）拷进 $B/lib，返回其真实文件路径
## 参数：$1 已解析的依赖路径（绝对）；返回：真实文件路径（stdout）
copy_lib() {
    local src="$1" real rbase sbase
    real="$(readlink -f "$src")"
    rbase="$(basename "$real")"
    sbase="$(basename "$src")"
    [ -f "$B/lib/$rbase" ] || cp -a "$real" "$B/lib/$rbase"
    if [ "$sbase" != "$rbase" ] && [ ! -e "$B/lib/$sbase" ]; then
        ln -sf "$rbase" "$B/lib/$sbase"
    fi
    printf '%s' "$B/lib/$rbase"
}

## collect_native_closure：递归收集所有非黑名单原生库到 $B/lib
## 参数：无；返回：无
collect_native_closure() {
    local -a queue=()
    local -A seen_real=()
    local f dep real soname
    mapfile -t queue < <(list_bundle_elfs)
    log "扫描 ${#queue[@]} 个 ELF 的原生库依赖闭包"
    while [ "${#queue[@]}" -gt 0 ]; do
        f="${queue[0]}"
        queue=("${queue[@]:1}")
        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            # 已在 bundle 内的（本轮拷贝进来的）跳过
            case "$dep" in "$B"/*) continue ;; esac
            soname="$(basename "$dep")"
            is_blacklisted "$soname" && continue
            real="$(readlink -f "$dep")"
            [ -n "${seen_real[$real]:-}" ] && continue
            seen_real[$real]=1
            copy_lib "$dep" >/dev/null
            log "  内置 $soname  ($(basename "$real"))"
            queue+=("$B/lib/$(basename "$real")")
        done < <(resolved_deps "$f")
    done
    log "原生库闭包完成：$B/lib 共 $(find "$B/lib" -maxdepth 1 -type f | wc -l) 个文件"
}

## verify_no_missing：复核所有 bundle ELF 无非黑名单的未解析依赖
## 参数：无；返回：无，发现不可解析依赖时退出
verify_no_missing() {
    local f missing bad="" line soname
    : > "$WORK_DIR/missing"
    while IFS= read -r f; do
        LD_LIBRARY_PATH="$B/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ldd "$f" 2>/dev/null |
            awk '/not found/{print $1}' >> "$WORK_DIR/missing" || true
    done < <(list_bundle_elfs)
    sort -u "$WORK_DIR/missing" -o "$WORK_DIR/missing"
    while IFS= read -r soname; do
        [ -n "$soname" ] || continue
        is_blacklisted "$soname" && continue
        bad="$bad $soname"
    done < "$WORK_DIR/missing"
    if [ -n "$bad" ]; then
        # 非黑名单依赖在构建机上都解析不到 → 必随包内置但采集失败，deb 一定残缺。
        # libGL 等显示栈已被黑名单过滤，能走到这里的都是真问题，必须失败暴露。
        die "原生库闭包不完整，以下依赖未解析且不在黑名单：$bad"
    fi
    log "依赖复核通过（未解析项均为黑名单系统库）"
}

## check_glibc_baseline：校验 bundle 内所有 .so 的最高 GLIBC 符号 ≤ 基线
## 参数：无；返回：无，超基线退出
check_glibc_baseline() {
    local f max
    while IFS= read -r f; do
        [ -z "$f" ] && continue
        max="$(objdump -T "$f" 2>/dev/null | grep -oE 'GLIBC_[0-9]+\.[0-9]+' |
            sed 's/GLIBC_//' | sort -uV | tail -1 || true)"
        if [ -n "$max" ] && [ "$(printf '%s\n%s\n' "$BASELINE" "$max" | sort -V | tail -1)" != "$BASELINE" ]; then
            die "$(basename "$f") 需要 GLIBC_$max，高于目标基线 GLIBC_$BASELINE"
        fi
    done < <(find "$B" -type f -name '*.so*')
    log "GLIBC 符号门禁通过：全部 ≤ $BASELINE"
}

## write_wrapper：为单个入口生成 shell wrapper（设置运行时环境）
## 参数：$1 入口名（libexec 下的脚本名）；返回：无
write_wrapper() {
    local name="$1"
    cat > "$B/bin/$name" <<EOF
#!/bin/sh
# managed-by: calibre-bundle-runtime
# 在启动 python 前设置运行时环境（LD_LIBRARY_PATH 必须在进程启动前生效）。
export LD_LIBRARY_PATH="/opt/calibre/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
export PYTHONPATH="/opt/calibre/lib/python3/dist-packages\${PYTHONPATH:+:\$PYTHONPATH}"
export QT_PLUGIN_PATH="/opt/calibre/lib/qt5/plugins"
if [ -z "\${QT_QPA_PLATFORM:-}" ]; then
    export QT_QPA_PLATFORM=xcb
fi
exec /opt/calibre/bin/python3.9 /opt/calibre/libexec/$name "\$@"
EOF
    chmod 0755 "$B/bin/$name"
}

## install_python_runtime：拷贝 python3.9 解释器 + 标准库 + 三方模块 + Qt 插件
## 参数：无；返回：无
install_python_runtime() {
    local pyver pybin stdlib dist
    pybin="$(command -v python3.9)"
    [ -n "$pybin" ] || die "构建机缺少 python3.9"
    pyver="$("$pybin" -c 'import sys;print("%d.%d"%sys.version_info[:2])')"
    log "捆绑 python $pyver 解释器：$pybin"
    cp -a "$pybin" "$B/bin/python3.9"
    ln -sf python3.9 "$B/bin/python3"

    stdlib="$(dirname "$(dirname "$pybin")")/lib/python$pyver"
    [ -d "$stdlib" ] || stdlib="/usr/lib/python$pyver"
    log "捆绑标准库：$stdlib"
    # 目标 $B/lib/pythonX.Y 已存在（setup.py 装了 init_calibre.py），用 /. 合并内容而非嵌套
    mkdir -p "$B/lib/python$pyver"
    cp -a "$stdlib"/. "$B/lib/python$pyver/"
    # 删除 __pycache__ 以减小体积（运行时会重建）
    find "$B/lib/python$pyver" -type d -name '__pycache__' -prune -exec rm -rf {} + 2>/dev/null || true

    for dist in /usr/lib/python3/dist-packages /usr/local/lib/python$pyver/dist-packages; do
        [ -d "$dist" ] || continue
        log "捆绑三方模块：$dist"
        mkdir -p "$B/lib/python3/dist-packages"
        cp -a "$dist"/. "$B/lib/python3/dist-packages/"
    done
    find "$B/lib/python3/dist-packages" -type d -name '__pycache__' -prune -exec rm -rf {} + 2>/dev/null || true

    # Qt5 插件（含 xcb 平台插件）
    local qtplug
    qtplug="$(ls -d /usr/lib/*/qt5/plugins 2>/dev/null | head -1 || true)"
    if [ -n "$qtplug" ]; then
        log "捆绑 Qt5 插件：$qtplug"
        mkdir -p "$B/lib/qt5"
        cp -a "$qtplug" "$B/lib/qt5/plugins"
    else
        warn "未找到 Qt5 插件目录，图形界面可能无法启动"
    fi
}

## restructure_bins：把 setup.py 生成的 python runscript 移到 libexec，bin 放 wrapper
## 参数：无；返回：无
restructure_bins() {
    local f name
    mkdir -p "$B/libexec"
    for f in "$PREFIX"/bin/*; do
        [ -f "$f" ] || continue
        name="$(basename "$f")"
        # calibre-uninstall 是 shell 脚本，不需要 python wrapper，原样放 bin
        if head -1 "$f" 2>/dev/null | grep -q 'python'; then
            cp -a "$f" "$B/libexec/$name"
            write_wrapper "$name"
        else
            cp -a "$f" "$B/bin/$name"
        fi
    done
    log "入口重排完成：bin=wrapper，libexec=真实 runscript"
}

## install_icon_and_desktop_entries：注入自定义应用图标与 .desktop 入口
## 说明：构建容器内 calibre 的桌面集成依赖 xdg-icon-resource，而无系统图标目录时会
##       直接失败（实测产出 0 个文件），因此这里不依赖上游集成，改为确定性生成：
##       1) 把 debian/icons/calibre.png 铺到 hicolor 各尺寸目录；
##       2) 覆盖 /opt/calibre 内自带的 calibre.png（窗口/任务栏图标）；
##       3) 写出 calibre / ebook-viewer / ebook-edit / lrfviewer 四个桌面入口。
## 参数：无；返回：无（写入 $OUT/usr/share 与 $B/share/calibre）
install_icon_and_desktop_entries() {
    local icon="$SCRIPT_DIR/../debian/icons/calibre.png"
    local size apps dir replaced=0

    mkdir -p "$OUT/usr/share/applications" "$OUT/usr/share/icons/hicolor"
    if [ ! -f "$icon" ]; then
        warn "未找到自定义图标 $icon，保留上游图标"
    else
        # hicolor 各尺寸：图标主题按 48/64/128/256/512 查找，统一放同一张 PNG 由桌面缩放
        for size in 16 24 32 48 64 128 256 512; do
            dir="$OUT/usr/share/icons/hicolor/${size}x${size}/apps"
            mkdir -p "$dir"
            cp -f "$icon" "$dir/calibre.png"
        done
        # 覆盖应用内使用的图标（关于对话框/窗口图标等），保证与桌面图标一致
        while IFS= read -r -d '' f; do
            cp -f "$icon" "$f"
            replaced=$((replaced+1))
        done < <(find "$B/share/calibre" -type f -name 'calibre.png' -print0 2>/dev/null)
        log "自定义图标已注入：hicolor 8 个尺寸，覆盖应用内 PNG $replaced 个"
    fi

    # 桌面入口统一使用 Icon=calibre
    write_desktop_entry "$OUT/usr/share/applications/calibre.desktop" \
        "calibre" "calibre" "E-book manager" "Manage and convert your e-book collection" \
        "Office;Viewer;" \
        "application/epub+zip;application/x-mobipocket-ebook;application/vnd.amazon.ebook;application/pdf;application/x-cbr;application/x-cbz;application/x-ms-reader;"
    write_desktop_entry "$OUT/usr/share/applications/calibre-ebook-viewer.desktop" \
        "E-book viewer" "ebook-viewer" "E-book viewer" "View e-books in various formats" \
        "Office;Viewer;" \
        "application/epub+zip;application/x-mobipocket-ebook;application/pdf;"
    write_desktop_entry "$OUT/usr/share/applications/calibre-ebook-edit.desktop" \
        "E-book editor" "ebook-edit" "E-book editor" "Edit e-book metadata and structure" \
        "Office;Editor;" \
        "application/epub+zip;"
    write_desktop_entry "$OUT/usr/share/applications/calibre-lrfviewer.desktop" \
        "LRF viewer" "lrfviewer" "LRF viewer" "View LRF e-books" \
        "Office;Viewer;" \
        "application/x-sony-bbeb;"
    log "桌面入口已生成：$(ls "$OUT/usr/share/applications" | tr '\n' ' ')"
}

## write_desktop_entry：生成单个 .desktop 文件
## 参数：$1 输出路径；$2 显示名；$3 可执行名；$4 GenericName；$5 注释；$6 Categories；$7 MimeType
## 返回：无
write_desktop_entry() {
    local path="$1" name="$2" exec_name="$3" generic="$4" comment="$5" cats="$6" mimes="$7"
    cat > "$path" <<EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=$name
GenericName=$generic
Comment=$comment
Exec=$exec_name %f
Icon=calibre
Terminal=false
Categories=$cats
MimeType=$mimes
StartupNotify=true
StartupWMClass=$exec_name
EOF
    chmod 0644 "$path"
}

## main：主流程；参数：$@；返回：无
main() {
    parse_args "$@"
    B="$OUT/opt/calibre"
    rm -rf "$OUT"
    mkdir -p "$B/bin" "$B/lib"
    WORK_DIR="$(mktemp -d)"

    # 1. 拷贝 calibre 本体（bin / lib / share）
    log "拷贝 calibre 本体：$PREFIX -> $B"
    cp -a "$PREFIX"/. "$B/"

    # 2. 捆绑 python 运行时与 Qt 插件
    install_python_runtime

    # 3. 入口重排：真实 runscript -> libexec，bin -> shell wrapper
    restructure_bins

    # 4. 原生库闭包
    collect_native_closure

    # 5. 复核 + GLIBC 门禁
    verify_no_missing
    check_glibc_baseline

    # 6. 自定义图标 + 桌面入口（不依赖构建机的 xdg 桌面集成）
    install_icon_and_desktop_entries

    log "打包完成：$B  ($(du -sh "$B" | cut -f1))"
    log "输出根：$OUT"
}

main "$@"
