#!/bin/sh
set -eu
cd "$(dirname "$0")"

if [ "$#" -eq 0 ]; then
    set -- rootless
elif [ "$#" -eq 1 ] && [ "$1" = all ]; then
    set -- rootful rootless roothide
fi

# Validate every scheme before starting a build.
for scheme in "$@"; do
    case "$scheme" in
        rootful|rootless|roothide) ;;
        *) printf 'Unknown scheme: %s\n' "$scheme" >&2; exit 2 ;;
    esac
done

: "${THEOS:?Set THEOS to a compatible Theos toolchain first}"
for scheme in "$@"; do
    package_scheme="$scheme"
    if [ "$scheme" = rootful ]; then package_scheme=""; fi
    printf '\nBuilding %s\n' "$scheme"
    make clean THEOS_PACKAGE_SCHEME="$package_scheme"
    make package THEOS_PACKAGE_SCHEME="$package_scheme"
done

# 打包后处理：deb 内 uid/gid 归一为 root:root，并注入 scripts/postinst。
# dylib/plist 路径由 roothide/theos 默认安装到
# var/jb/Library/MobileSubstrate/DynamicLibraries/（与 K2gecamen/SneakyCam 一致，
# 也是 NathanLR v2 注入 mediaserverd/cameracaptured 守护进程所扫描的目录）。
if command -v python3 >/dev/null 2>&1; then
    for deb in packages/*.deb; do
        [ -e "$deb" ] || continue
        python3 scripts/fix_deb_owner.py "$deb"
    done
else
    printf 'WARNING: python3 not found; deb post-processing was NOT applied\n' >&2
fi

echo "=== 最终 deb 内容 ==="
for deb in packages/*.deb; do
    [ -e "$deb" ] || continue
    dpkg-deb -c "$deb" || true
done
