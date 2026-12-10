#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
fix_deb_owner.py — 越狱 deb 打包后处理（AxsYinCamera 通用版）。

做两件事：

1) 属主归一：把 deb 内所有文件/目录的 uid/gid 统一为 root:root(0:0)。
   GitHub Actions 的 macOS runner 上，Theos 自带 fakeroot.sh 找不到
   fakeroot/fauxsu 时会以构建用户(uid=501)运行 dm.pl，导致 deb 内属主为
   501:20；越狱包规范应为 root:wheel，个别注入器/安装器可能拒绝加载。

2) 不做任何路径迁移：YinCamera 的 dylib/plist 由 roothide/theos 默认安装到
   var/jb/Library/MobileSubstrate/DynamicLibraries/（与 K2gecamen/SneakyCam/
   AxsStealthCam v22 完全一致，是 NathanLR v2 注入 mediaserverd/cameracaptured
   守护进程所扫描的目录）。本脚本只归零属主并注入 postinst，原样保留 Theos
   打包出的目录结构。

不改变压缩格式（Theos rootless 产物为 control.tar.gz + data.tar.lzma，
lzma 已在目标设备验证可安装），仅解析 ar、解压 tar、归零属主、注入脚本、
用相同格式重新压缩并按原成员顺序重建 ar。

用法：python3 fix_deb_owner.py <file.deb> [more.deb ...]
"""

import sys
import io
import os
import gzip
import lzma
import tarfile

AR_MAGIC = b"!<arch>\n"
AR_FMAG = b"`\n"

# 注意：YinCamera 不做路径迁移；dylib/plist 由 roothide/theos 默认输出到
# var/jb/Library/MobileSubstrate/DynamicLibraries/。此常量仅作历史对照，未使用。
DYN_DIR = "var/jb/Library/MobileSubstrate/DynamicLibraries/"

# 安装后脚本：强制注入到 control.tar（./postinst，root:root 0755）。
# 不依赖 Theos 对 layout/DEBIAN 的处理行为，保证 mediaserverd 重启逻辑一定生效。
POSTINST_NAME = "./postinst"


def _load_postinst_bytes() -> bytes:
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "postinst")
    with open(path, "rb") as f:
        return f.read()


def parse_ar(data: bytes):
    if data[:8] != AR_MAGIC:
        raise ValueError("not a valid ar/deb archive (bad global magic)")
    members = []
    off = 8
    while off + 60 <= len(data):
        hdr = data[off:off + 60]
        if hdr[58:60] != AR_FMAG:
            raise ValueError("bad ar member magic at offset %d: %r" % (off, hdr[58:60]))
        name = hdr[0:16].decode("ascii").strip()
        mtime = hdr[16:28].decode("ascii").strip() or "0"
        mode = hdr[40:48].decode("ascii").strip() or "100644"
        size = int(hdr[48:58].decode("ascii").strip())
        start = off + 60
        body = data[start:start + size]
        if len(body) != size:
            raise ValueError("truncated ar member %s" % name)
        members.append({"name": name, "mtime": mtime, "mode": mode, "body": body})
        off = start + size
        if size % 2 == 1:  # ar 成员数据按 2 字节对齐，奇数补一个 \n
            off += 1
    return members


def _decompress(body: bytes, name: str) -> bytes:
    if name.endswith(".tar.gz") or name.endswith(".tgz"):
        return gzip.decompress(body)
    if name.endswith(".tar.lzma"):
        return lzma.decompress(body)  # FORMAT_AUTO，兼容 alone/xz
    if name.endswith(".tar.xz"):
        return lzma.decompress(body)
    if name.endswith(".tar"):
        return body
    raise ValueError("unsupported tar member: %s" % name)


def _compress(tar_bytes: bytes, name: str) -> bytes:
    if name.endswith(".tar.gz") or name.endswith(".tgz"):
        return gzip.compress(tar_bytes, compresslevel=9, mtime=0)
    if name.endswith(".tar.lzma"):
        # .lzma 旧格式（FORMAT_ALONE），与 Theos/dm.pl 产物一致，iOS 老 dpkg 可解。
        return lzma.compress(tar_bytes, format=lzma.FORMAT_ALONE, preset=9)
    if name.endswith(".tar.xz"):
        return lzma.compress(tar_bytes, format=lzma.FORMAT_XZ, preset=9)
    return tar_bytes


def _norm_name(name: str) -> str:
    n = name
    while n.startswith("./"):
        n = n[2:]
    return n


def rewrite_tar(body: bytes, name: str):
    # 路径迁移/补目录只作用于 data.tar；control.tar.gz 仅做属主归一，
    # 否则会把 data 目录误塞进 control archive，导致 dpkg 警告甚至安装异常。
    is_data = "data.tar" in name
    raw = _decompress(body, name)
    src = tarfile.open(fileobj=io.BytesIO(raw), mode="r:*")
    out = io.BytesIO()
    # USTAR 最保守，目标路径均短于 100 字符；避免 PAX 扩展在老 dpkg 上的兼容问题。
    dst = tarfile.open(fileobj=out, mode="w", format=tarfile.USTAR_FORMAT)
    moved = []
    present_dirs = set()
    try:
        for member in src.getmembers():
            if is_data:
                # v11：不做任何路径迁移——dylib/plist 保持在
                # var/jb/Library/MobileSubstrate/DynamicLibraries/（与 K2 一致）。
                pass
            else:
                # control.tar：丢弃已有 postinst（若 Theos 生成过），稍后统一注入我们的版本。
                if _norm_name(member.name) in ("postinst", "DEBIAN/postinst"):
                    continue
            if member.isdir():
                present_dirs.add(member.name.rstrip("/") + "/")
            member.uid = 0
            member.gid = 0
            member.uname = "root"
            member.gname = "root"
            if member.isfile():
                f = src.extractfile(member)
                dst.addfile(member, f)
            else:
                dst.addfile(member)

        # v11：data.tar 不再补目录（保持 K2 原始布局，Theos 已建好全部目录）。
        if not is_data:
            # control.tar：注入安装后脚本（重启 mediaserverd/cameracaptured/SpringBoard）。
            content = _load_postinst_bytes()
            ti = tarfile.TarInfo(name=POSTINST_NAME)
            ti.type = tarfile.REGTYPE
            ti.size = len(content)
            ti.mode = 0o755
            ti.uid = 0
            ti.gid = 0
            ti.uname = "root"
            ti.gname = "root"
            ti.mtime = 0
            dst.addfile(ti, io.BytesIO(content))
            moved.append("control: injected %s (0755 root:root)" % POSTINST_NAME)
    finally:
        dst.close()
        src.close()
    return _compress(out.getvalue(), name), moved


def build_ar(members) -> bytes:
    out = bytearray(AR_MAGIC)
    for m in members:
        name_b = m["name"].encode("ascii")
        if len(name_b) > 16:
            raise ValueError("ar member name too long: %s" % m["name"])
        hdr = bytearray(60)
        hdr[0:16] = name_b.ljust(16, b" ")
        hdr[16:28] = m["mtime"].encode("ascii").ljust(12, b" ")
        hdr[28:34] = b"0".ljust(6, b" ")   # uid
        hdr[34:40] = b"0".ljust(6, b" ")   # gid
        hdr[40:48] = m["mode"].encode("ascii").ljust(8, b" ")
        hdr[48:58] = str(len(m["body"])).encode("ascii").ljust(10, b" ")
        hdr[58:60] = AR_FMAG
        out += hdr
        out += m["body"]
        if len(m["body"]) % 2 == 1:
            out += b"\n"
    return bytes(out)


def fix_deb(path: str) -> bool:
    with open(path, "rb") as f:
        data = f.read()
    members = parse_ar(data)
    all_moved = []
    for m in members:
        n = m["name"]
        if n.endswith((".tar.gz", ".tgz", ".tar.lzma", ".tar.xz", ".tar")):
            new_body, moved = rewrite_tar(m["body"], n)
            if moved:
                all_moved.extend(moved)
            m["body"] = new_body
    new_data = build_ar(members)
    with open(path, "wb") as f:
        f.write(new_data)
    print("[fix_deb] %s: %d -> %d bytes" % (path, len(data), len(new_data)))
    for mv in all_moved:
        print("           moved: %s" % mv)
    if not all_moved:
        print("           (no path migration applied)")
    return True


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("usage: fix_deb_owner.py <file.deb> [more.deb ...]", file=sys.stderr)
        sys.exit(2)
    for p in sys.argv[1:]:
        fix_deb(p)
