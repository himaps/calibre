#!/usr/bin/env bash
# =============================================================================
# calibre deb 产物自检脚本（在目标同源的 arm64 容器内以 root 执行）
#
# 检查项：
#   1. 包内容断言：应用本体、包装脚本模板、内置私有库确实在包里；
#   2. 依赖断言：Depends 只含系统必然存在的基础库，不含需要安装的运行库；
#   3. 私有库闭包：libqxcb.so 的 xcb / xkbcommon 系依赖必须可解析；
#   4. 零升级断言：dpkg -i 前后系统包快照比对，只允许新增 calibre；
#   5. 可运行断言：安装后 `calibre --version` 输出正确版本号。
#
# 用法：bash scripts/verify-deb.sh dist/calibre_7.12.0_arm64.deb
# =============================================================================
set -euo pipefail

DEB="${1:-}"
TMP=""

# 与 bundle-runtime.sh 一致的黑名单：这些库由目标机系统/桌面/显卡驱动提供，
# 不随包内置。ldd 报 “not found” 时若命中黑名单则视为正常（由目标机提供）。
BLACKLIST_RE='^(libc\.so|libm\.so|libdl\.so|libpthread\.so|librt\.so|libresolv\.so|libutil\.so|libnsl\.so|libanl\.so|libBrokenLocale\.so|libthread_db\.so|ld-linux.*|libGL\.so|libGLX\.so|libGLdispatch\.so|libOpenGL\.so|libEGL\.so|libGLESv[0-9]\.so|libgbm\.so|libdrm\.so|libglapi\.so|libvulkan\.so|libX11\.so|libX11-xcb\.so|libxcb\.so|libXext\.so|libXrender\.so|libXi\.so|libXrandr\.so|libXcursor\.so|libXfixes\.so|libXinerama\.so|libXcomposite\.so|libXdamage\.so|libXss\.so|libXtst\.so|libXau\.so|libXdmcp\.so|libSM\.so|libICE\.so|libwayland.*|libpixman\.so|libxml2\.so|libffi\.so|libglib-2\.0\.so|libgobject-2\.0\.so|libgio-2\.0\.so|libgmodule-2\.0\.so|libgthread-2\.0\.so|libpcre2?-8\.so|libgtk.*|libgdk.*|libpango.*|libcairo.*|libatk.*|libgdk_pixbuf.*|libz\.so|libbz2\.so|liblzma\.so|libzstd\.so|liblz4\.so|libdbus-1\.so|libsystemd\.so|libudev\.so|libpam.*|libselinux\.so|libnspr4\.so|libnss3\.so|libnssutil3\.so|libsmime3\.so|libplc4\.so|libplds4\.so|libexslt\.so|libgssapi_krb5\.so|libkrb5.*\.so|libk5crypto\.so|libcom_err\.so|libkeyutils\.so)'

## log：输出绿色进度日志
log() {
    printf '\033[1;32m[verify]\033[0m %s\n' "$*"
}

## die：输出错误并退出
## 参数：$1 错误信息
die() {
    printf '\033[1;31m[verify]\033[0m %s\n' "$*" >&2
    exit 1
}

## cleanup：退出时清理临时解包目录
cleanup() {
    if [ -n "$TMP" ] && [ -d "$TMP" ]; then
        rm -rf "$TMP"
    fi
}
trap cleanup EXIT

## assert_in_deb：断言 deb 中包含指定路径
## 参数：$1 包内路径（以 ./ 开头）
## 返回：无，缺失时退出
assert_in_deb() {
    local path="$1" listing
    listing="$(dpkg-deb -c "$DEB")"
    case "$listing" in
        *"$path"*) ;;
        *) die "包内缺少 $path（疑似构建不完整）" ;;
    esac
}

## assert_depends：断言 Depends 不会触发系统包安装或升级
## 参数：无
## 返回：无，不合规时退出
assert_depends() {
    local info
    info="$(dpkg-deb -f "$DEB" Depends)"
    case "$info" in
        *libc6*) ;;
        *) die "Depends 缺少 libc6：$info" ;;
    esac
    if [[ "$info" =~ libxcb|libegl|libopengl|xdg-utils|libxkbcommon ]]; then
        die "Depends 含有需要在目标机安装的运行库（离线环境会失败）：$info"
    fi
}

## assert_private_libs：断言 Qt 关键二进制的私有库族全部可解析
## 说明：除 xcb 平台插件外，也检查 libQt5Widgets（PyQt5 导入时最先加载的模块，
##       历史上 libharfbuzz 缺库就挂在这里）。
## 参数：无
## 返回：无，缺失时退出
assert_private_libs() {
    local plugin widgets target missing lib bad=""
    dpkg-deb -x "$DEB" "$TMP/root"
    plugin="$(find "$TMP/root/opt/calibre" -name 'libqxcb.so' -print -quit)"
    [ -n "$plugin" ] || die "包内未找到 Qt xcb 平台插件 libqxcb.so"
    widgets="$(find "$TMP/root/opt/calibre/lib" -maxdepth 1 -name 'libQt5Widgets.so.5*' -print -quit)"

    for target in "$plugin" ${widgets:+"$widgets"}; do
        bad=""
        missing="$(LD_LIBRARY_PATH="$TMP/root/opt/calibre/lib" ldd "$target" 2>/dev/null |
            awk '/not found/{print $1}' | sort -u || true)"
        while IFS= read -r lib; do
            [ -z "$lib" ] && continue
            # 黑名单库由目标机系统/桌面提供，未解析属预期；其余必须随包内置。
            if [[ "$lib" =~ $BLACKLIST_RE ]]; then
                continue
            fi
            bad="$bad $lib"
        done <<< "$missing"
        if [ -n "$bad" ]; then
            printf '[verify] %s 存在未解析且未内置的依赖：%s\n' "$(basename "$target")" "$bad" >&2
            LD_LIBRARY_PATH="$TMP/root/opt/calibre/lib" ldd "$target" >&2 || true
            die "私有库闭包不完整（见上）"
        fi
    done
    log "私有库闭包检查通过（libqxcb / QtWidgets 非系统依赖全部可解析）"
}

## assert_no_upgrade：安装前后 dpkg 快照比对，断言零升级
## 参数：无
## 返回：无，发生系统包变更时退出
assert_no_upgrade() {
    local before after diff_out
    before="$(dpkg-query -W -f='${Package} ${Version}\n' | sort)"
    if ! dpkg -i "$DEB" >"$TMP/dpkg.log" 2>&1; then
        cat "$TMP/dpkg.log" >&2
        die "dpkg -i 安装失败"
    fi
    after="$(dpkg-query -W -f='${Package} ${Version}\n' | sort)"

    diff_out="$(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after" | grep -v '^calibre ') || true)"
    if [ -n "$diff_out" ]; then
        printf '%s\n' "$diff_out" >&2
        die "安装过程改动了系统包（违反零升级红线）"
    fi
    log "零升级断言通过：仅新增 calibre，无系统包被升级或替换"
}

## assert_runs：断言安装后的程序可正常执行并输出版本号
## 说明：calibre --version 输出的版本串会省略末尾的 .0（如包版本 5.44.0 输出
##       "calibre (calibre 5.44)"），因此同时接受 X.Y.Z 与 X.Y 两种写法。
## 参数：无
## 返回：无，失败时退出
assert_runs() {
    local expected want out
    expected="$(dpkg-deb -f "$DEB" Version)"
    want="${expected%.0}"
    # 容器无显示，用 offscreen 平台；calibre --version 不初始化 GUI 但保险起见
    out="$(QT_QPA_PLATFORM=offscreen /opt/calibre/bin/calibre --version 2>&1 || true)"
    case "$out" in
        *"$expected"*|*"$want"*) ;;
        *)
            printf '%s\n' "$out" >&2
            die "calibre --version 未输出预期版本 $expected"
            ;;
    esac
    log "运行检查通过：$(printf '%s\n' "$out" | awk 'NR==1')"
}

## main：自检主流程
## 参数：$@ 命令行参数
## 返回：无
main() {
    if [ -z "$DEB" ] || [ ! -f "$DEB" ]; then
        die "用法：$0 <deb 文件路径>"
    fi
    TMP="$(mktemp -d)"

    assert_in_deb "./opt/calibre/bin/calibre"
    assert_in_deb "./opt/calibre/bin/python3.9"
    assert_in_deb "./opt/calibre/lib/qt5/plugins/platforms/libqxcb.so"
    assert_in_deb "./usr/share/calibre-deb/wrapper.sh.in"
    assert_in_deb "./usr/bin/calibre"
    # 自定义图标与桌面入口（需求：程序图标替换为设计稿）
    assert_in_deb "./usr/share/applications/calibre.desktop"
    assert_in_deb "./usr/share/icons/hicolor/512x512/apps/calibre.png"
    log "包内容断言通过"

    assert_depends
    log "依赖断言通过（无系统级运行库依赖）"

    assert_private_libs
    assert_no_upgrade
    assert_runs
    log "全部自检通过：$DEB"
}

main "$@"
