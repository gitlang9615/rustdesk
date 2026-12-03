#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
RustDesk 客户端定制脚本
在 fork 后的 rustdesk 仓库中修改源码常量：
  1. 服务器地址 RENDEZVOUS_SERVERS
  2. 服务器公钥 RS_PUB_KEY
  3. 品牌名 APP_NAME
  4. 锁死仅被控 HARD_SETTINGS[conn-type]=incoming
  5. 应用图标（res/ 目录）

用法：
  python3 customize.py --server ecs.winwave.com.cn:21116 \
      --key '服务器公钥' --app-name '成都万纬信息技术有限公司' \
      --repo /path/to/rustdesk --icon /path/to/icon_256.png

注意：hbb_common 是 rustdesk 的子模块，位于 <repo>/libs/hbb_common
"""
import argparse
import re
import shutil
import sys
from pathlib import Path

BRAND_APP_NAME = "WinWave Remote"  # 英文名，避免中文导致的路径/兼容问题

# Windows runner 默认 cp1252 控制台无法输出中文日志（UnicodeEncodeError），强制 UTF-8
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="backslashreplace")
    except (AttributeError, ValueError):
        pass


def log(msg):
    print(f"[customize] {msg}")


def fail(msg):
    print(f"[ERROR] {msg}", file=sys.stderr)
    sys.exit(1)


def replace_once(content: str, pattern: str, replacement: str, label: str) -> str:
    """用正则精确替换一次，失败即报错。"""
    new, n = re.subn(pattern, replacement, content, count=1, flags=re.M)
    if n != 1:
        fail(f"替换失败（匹配 {n} 次）：{label}\n  请检查源码版本是否已变化。")
    log(f"OK  {label}")
    return new


def patch_hbb_common(repo: Path, server: str, key: str, app_name: str, mode: str = "incoming",
                     auth_url: str = ""):
    cfg = repo / "libs" / "hbb_common" / "src" / "config.rs"
    if not cfg.exists():
        fail(f"找不到 {cfg}，请确认已 clone 子模块：git submodule update --init --recursive")
    src = cfg.read_text(encoding="utf-8")

    # 1. 服务器地址（留空则保持源码现值）
    if server:
        src = replace_once(
            src,
            r'pub const RENDEZVOUS_SERVERS: &\[&str\] = &\[[^\]]*\];',
            f'pub const RENDEZVOUS_SERVERS: &[&str] = &["{server}"];',
            "RENDEZVOUS_SERVERS 服务器地址",
        )
    else:
        log("SKIP  RENDEZVOUS_SERVERS（未提供 --server，保持现值）")

    # 2. 服务器公钥（留空则保持源码现值）
    if key:
        src = replace_once(
            src,
            r'pub const RS_PUB_KEY: &str = "[^"]*";',
            f'pub const RS_PUB_KEY: &str = "{key}";',
            "RS_PUB_KEY 公钥",
        )
    else:
        log("SKIP  RS_PUB_KEY（未提供 --key，保持现值）")

    # 3. 品牌名（英文名，避免中文路径问题）
    src = replace_once(
        src,
        r'(pub static ref APP_NAME: RwLock<String> = RwLock::new\(")[^"]*("\.to_owned\(\)\);)',
        rf'\g<1>{app_name}\g<2>',
        "APP_NAME 品牌名",
    )

    # 4. 连接类型开关（幂等：已是目标状态则跳过）
    #    incoming = 锁死仅被控（发给客户的版本）
    #    full     = 完整版可主控可被控（运维自用版本）
    default_block = 'pub static ref HARD_SETTINGS: RwLock<HashMap<String, String>> = Default::default();'
    incoming_block = (
        'pub static ref HARD_SETTINGS: RwLock<HashMap<String, String>> = {\n'
        '        let mut map = HashMap::new();\n'
        '        map.insert("conn-type".to_string(), "incoming".to_string());\n'
        '        RwLock::new(map)\n'
        '    };'
    )
    has_incoming = 'map.insert("conn-type".to_string(), "incoming".to_string());' in src
    if mode == "incoming":
        if has_incoming:
            log("SKIP  HARD_SETTINGS 已是仅被控")
        else:
            src = replace_once(
                src,
                re.escape(default_block),
                incoming_block,
                "HARD_SETTINGS 锁死仅被控",
            )
    else:  # full
        if not has_incoming:
            log("SKIP  HARD_SETTINGS 已是完整版（无仅被控锁）")
        else:
            src = replace_once(
                src,
                re.escape(incoming_block),
                default_block,
                "HARD_SETTINGS 恢复完整版（解除仅被控锁）",
            )

    # 5. 认证服务地址（工程师版填 URL；客户版留空 = 闸门不生效。幂等替换）
    src = replace_once(
        src,
        r'pub const WINWAVE_AUTH_URL: &str = "[^"]*";',
        f'pub const WINWAVE_AUTH_URL: &str = "{auth_url}";',
        "WINWAVE_AUTH_URL 认证服务地址",
    )

    cfg.write_text(src, encoding="utf-8")
    log(f"已写入 {cfg}")


def patch_dart_auth_url(repo: Path, auth_url: str):
    """flutter/lib/consts.dart 里的 kWinWaveAuthUrl（Flutter 层闸门开关）。幂等替换。"""
    f = repo / "flutter" / "lib" / "consts.dart"
    if not f.exists():
        fail(f"找不到 {f}")
    src = f.read_text(encoding="utf-8")
    new, n = re.subn(
        r"const kWinWaveAuthUrl = '[^']*';",
        f"const kWinWaveAuthUrl = '{auth_url}';",
        src,
        count=1,
        flags=re.M,
    )
    if n != 1:
        fail("替换失败：consts.dart 中未找到 kWinWaveAuthUrl 常量，请检查源码版本。")
    f.write_text(new, encoding="utf-8")
    log(f"OK  kWinWaveAuthUrl 认证服务地址（Flutter 层）")


def patch_branding(repo: Path, icon_path: Path):
    """替换图标资源。RustDesk 图标散落在 res/ 与 flutter/ 目录。"""
    targets = []

    # res/ 下的常见图标文件名
    for name in ["icon.png", "logo.png", "app-icon.png"]:
        for p in repo.rglob(name):
            if "target" in p.parts:
                continue
            targets.append(p)

    # 只替换尺寸明显是方形的应用图标；跳过宽幅 logo 以防破坏布局
    replaced = 0
    for p in targets:
        try:
            from PIL import Image
            w, h = Image.open(p).size
            if w == h and w >= 32:
                shutil.copyfile(icon_path, p)
                replaced += 1
                log(f"OK  图标替换 {p.relative_to(repo)}")
        except Exception:
            pass

    if replaced == 0:
        log("WARN 未自动替换任何图标（可能图标名不同），请手动替换 res/ 下的方形图标")


def patch_package_name(repo: Path):
    """【已禁用】改 Cargo.toml 包名会导致 default-run target not found 编译失败，
    且官方 workflow 大量硬编码 rustdesk.exe 路径。品牌显示靠 APP_NAME 与图标，
    exe 文件名保持 rustdesk 不动，分发时由装机脚本改名。"""
    log("SKIP  Cargo.toml 包名（保持 rustdesk，见注释说明）")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True, help="fork 后的 rustdesk 仓库路径")
    ap.add_argument("--server", default="", help="服务器地址（留空保持源码现值）")
    ap.add_argument("--key", default="", help="服务器公钥 RS_PUB_KEY（留空保持现值）")
    ap.add_argument("--app-name", default=BRAND_APP_NAME, help="应用英文名")
    ap.add_argument("--profile", choices=["customer", "engineer"],
                    help="customer=客户被控版（锁被控+无认证）；engineer=工程师版（完整版+登录闸门+上报）。"
                         "设置后会覆盖 --mode/--auth-url")
    ap.add_argument("--mode", choices=["incoming", "full"], default="full",
                    help="incoming=锁死仅被控（客户版）；full=完整版可主控可被控（工程师版）")
    ap.add_argument("--auth-url", default="", help="认证服务地址（工程师版必填，客户版留空）")
    ap.add_argument("--icon", help="256x256 方形图标 PNG 路径")
    args = ap.parse_args()

    if args.profile == "customer":
        args.mode, args.auth_url = "incoming", ""
    elif args.profile == "engineer":
        args.mode, args.auth_url = "full", (
            args.auth_url or "https://ecs.winwave.com.cn/rustdesk-auth")

    if args.mode == "full" and not args.auth_url:
        log("WARN  完整版未配置 --auth-url，登录闸门不会生效")

    repo = Path(args.repo).resolve()
    if not (repo / "libs" / "hbb_common").exists():
        fail(f"{repo} 看起来不是 rustdesk 仓库")

    log(f"开始定制：{repo}（模式：{args.mode}，认证：{args.auth_url or '无'}）")
    patch_hbb_common(repo, args.server, args.key, args.app_name, args.mode,
                     args.auth_url)
    patch_dart_auth_url(repo, args.auth_url)
    patch_package_name(repo)
    if args.icon:
        icon = Path(args.icon).resolve()
        if not icon.exists():
            fail(f"图标不存在：{icon}")
        patch_branding(repo, icon)

    log("=" * 50)
    log("定制完成！下一步：")
    log("  git add -A && git commit -m 'customize winwave client'")
    log("  git push")
    log("  然后打 tag 触发编译：git tag v1.0.0 && git push origin v1.0.0")


if __name__ == "__main__":
    main()
