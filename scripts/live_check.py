#!/usr/bin/env python3
"""Capture read-only pages from one existing Debug build, without rebuilding or signing."""
import argparse
import os
from pathlib import Path
import re
import shlex
import struct
import subprocess
import tempfile
import time
import zlib

from debug_build_fingerprint import require_fresh_debug_app

ROOT = Path(__file__).resolve().parents[1]
WINDOW_PROBE = r'''
import CoreGraphics
import Foundation
let number = UInt32(CommandLine.arguments[1])!
let pid = Int(CommandLine.arguments[2])!
let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]] ?? []
guard list.contains(where: { ($0[kCGWindowOwnerPID as String] as? Int) == pid }) else { exit(1) }
print("owned")
'''


def png_dimensions(path):
    data = path.read_bytes()
    if len(data) < 24 or data[:8] != b"\x89PNG\r\n\x1a\n" or data[12:16] != b"IHDR":
        raise RuntimeError("invalid in-app PNG")
    offset, ended, has_pixels = 8, False, False
    while offset + 12 <= len(data):
        length = struct.unpack(">I", data[offset:offset + 4])[0]
        end = offset + length + 12
        if end > len(data):
            raise RuntimeError("truncated in-app PNG")
        kind = data[offset + 4:offset + 8]
        expected_crc = struct.unpack(">I", data[end - 4:end])[0]
        if zlib.crc32(data[offset + 4:end - 4]) != expected_crc:
            raise RuntimeError("in-app PNG checksum mismatch")
        has_pixels |= kind == b"IDAT"
        offset = end
        if kind == b"IEND":
            ended = length == 0 and offset == len(data)
            break
    if not ended or not has_pixels:
        raise RuntimeError("truncated in-app PNG")
    width, height = struct.unpack(">II", data[16:24])
    if width < 700 or height < 500:
        raise RuntimeError(f"in-app snapshot is too small: {width}x{height}")
    return width, height


def capture_in_app(argv, app, snapshot, destination, wait, env=None, timeout=None):
    """Capture only this child process; never activate it or invoke screen recording."""
    destination.unlink(missing_ok=True)
    snapshot.unlink(missing_ok=True)
    log_path = destination.with_suffix(".log")
    argv = [*argv, "--ui-quiet", "--ui-snapshot", str(snapshot), str(wait)]
    with log_path.open("w") as log:
        process = subprocess.Popen(argv, stdout=log, stderr=subprocess.STDOUT, env=env)
        state = app.parent / f"capture-{process.pid}.state"
        try:
            deadline = time.monotonic() + (timeout if timeout is not None else wait + 15)
            while True:
                state_value = state.read_text().strip() if state.exists() else "missing"
                if state_value == "blocked":
                    raise RuntimeError(f"authentication panel active; snapshot skipped (log: {log_path})")
                if snapshot.exists() and state_value == "ready":
                    dimensions = png_dimensions(snapshot)
                    destination.write_bytes(snapshot.read_bytes())
                    return dimensions
                code = process.poll()
                if code is not None:
                    raise RuntimeError(f"app exited before snapshot (exit={code}; log: {log_path}); check build freshness and launch arguments")
                if time.monotonic() >= deadline:
                    raise RuntimeError(f"in-app snapshot timed out (state={'ready' if state.exists() else 'missing'}; log: {log_path})")
                time.sleep(.05)
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill(); process.wait()
            state.unlink(missing_ok=True)

def capture_labels(pages):
    """Keep each route's capture, even for two searches or two videos in the same run."""
    used = set()
    for page in pages:
        label = page.replace(":", "-") if page.startswith(("anime:", "cinema:", "moment:", "article:", "messages:", "settings:", "downloads:")) else page.split(":", 1)[0]
        base = re.sub(r"[^a-zA-Z0-9_-]", "-", label)
        label = base
        suffix = 1
        while label.lower() in used:
            suffix += 1
            label = f"{base}-{suffix}"
        used.add(label.lower())
        yield label


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=ROOT / ".build/ui/满屏 Debug.app")
    parser.add_argument("--output", type=Path, default=None)
    parser.add_argument("--pages", default="recommended,popular,ranking,partitions,search:动画,space,following,followers,favorites,later,history,moment,anime,anime:index,cinema,cinema:tv,cinema:documentary,live,article,article:ranking,messages:reply,messages:at,messages:like,messages:chat,settings,settings:playback,settings:danmaku,settings:network,settings:ai,downloads")
    parser.add_argument("--pgc", help="Optional public ss/ep identifier for native PGC playback")
    parser.add_argument("--video", help="Optional public AV/BV identifier for the playback page")
    parser.add_argument("--wait", type=float, default=30, help="Seconds per page; allow the build in a firewall on first launch")
    parser.add_argument("--fixture", action="store_true", help="Offline check using isolated synthetic samples")
    parser.add_argument("--in-app-snapshot", action="store_true",
        help="Use a fresh verified Debug build, --ui-quiet and native snapshots; never activate or screen-capture")
    parser.add_argument("--theme", choices=["dark", "light"], default="dark")
    parser.add_argument("--video-tab", choices=["info", "parts", "episodes", "seasons", "collections", "related", "comments", "ai"])
    parser.add_argument("--ai-preview", action="store_true", help="Synthetic AI answer preview; fixture only")
    parser.add_argument("--ai-provider", help="Expand one provider's configuration card; fixture only")
    parser.add_argument("--ai-scene", choices=["intro", "chapters", "context", "highlights", "comments", "clips", "official", "settings"],
        help="AI panel scene with the offline fixture service (use with --video-tab ai; settings: 设置 › AI lower groups first); fixture only")
    parser.add_argument("--mini", action="store_true",
        help="Fixture only: open the mini window (小窗) on video pages, controls pinned, and capture it as <page>-mini.png")
    parser.add_argument("--app-args", default="",
        help="Extra launch arguments for the app, e.g. \"--ui-bar-drag insert --ui-player-bar quality,speed\"")
    parser.add_argument("--window-size", nargs=2, type=int, metavar=("WIDTH", "HEIGHT"), default=(1362, 895),
        help="Main window content size in points (720–3840 × 600–2160), e.g. 900 700 to check the narrow player panel")
    args = parser.parse_args()
    if (args.ai_preview or args.ai_provider or args.ai_scene) and not args.fixture:
        parser.error("--ai-preview requires --fixture; live checks never generate paid AI responses")
    if args.mini and not args.fixture:
        parser.error("--mini requires --fixture")
    if args.in_app_snapshot and args.mini:
        parser.error("--in-app-snapshot captures the main window; --mini is not supported")
    if not (720 <= args.window_size[0] <= 3840 and 600 <= args.window_size[1] <= 2160):
        parser.error("--window-size must be within 720–3840 × 600–2160")
    if not 1 <= args.wait <= 120:
        parser.error("--wait must be between 1 and 120")
    if args.video and not re.fullmatch(r"(?:BV[0-9A-Za-z]{10}|av[1-9][0-9]*)", args.video):
        parser.error("--video must be a public AV/BV identifier")
    if args.pgc and not re.fullmatch(r"(?:ss|ep)[1-9][0-9]*", args.pgc):
        parser.error("--pgc must be a public ss/ep identifier")
    app = args.app.resolve()
    binary = app / "Contents/MacOS/Manping"
    if not binary.is_file():
        parser.error("Build the Debug app once before running this script")
    if args.in_app_snapshot:
        try:
            fingerprint = require_fresh_debug_app(ROOT, app)
        except (OSError, RuntimeError) as error:
            parser.error(str(error))
        print(f"Verified Debug source fingerprint: {fingerprint}", flush=True)
    output = (args.output or (ROOT / "docs/screenshots/fixture" if args.fixture and not args.in_app_snapshot else ROOT / ".build/live-private")).resolve()
    if (not args.fixture or args.in_app_snapshot) and not output.is_relative_to((ROOT / ".build/live-private").resolve()):
        parser.error("Live screenshots contain account information; save only under .build/live-private")
    output.mkdir(parents=True, exist_ok=True)
    pages = [page for page in args.pages.split(",") if page]
    if args.video:
        pages.append("video:" + args.video)
    print("使用同一构建；本脚本不构建、不签名、不执行账号写操作。", flush=True)
    if not args.fixture:
        print("首次请求时请在防火墙软件中放行此构建；请预先完成登录，截图期间不打开登录面板。", flush=True)
    if args.pgc:
        pages.append("pgc:" + args.pgc)
    failures = []
    with tempfile.TemporaryDirectory(prefix="manping-live-check-") as temporary:
        probe = Path(temporary) / "window.swift"
        probe.write_text(WINDOW_PROBE)
        env = dict(os.environ, DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer")
        for index, (page, label) in enumerate(zip(pages, capture_labels(pages)), 1):
            destination = output / (label + ".png")
            mini = args.mini and page.startswith("video:")
            argv = [str(binary), "--ui-page", page, "--ui-theme", args.theme,
                "--ui-window-size", str(args.window_size[0]), str(args.window_size[1])]
            if args.fixture:
                argv += ["--ui-fixture", "--skip-auth"]
            if args.video_tab and page.startswith(("video:", "pgc:")):
                argv += ["--ui-video-tab", args.video_tab]
            if args.ai_preview:
                argv += ["--ui-ai-preview"]
            argv += shlex.split(args.app_args)
            if args.ai_provider:
                argv += ["--ui-ai-provider", args.ai_provider]
            if args.ai_scene:
                argv += ["--ui-ai-scene", args.ai_scene]
            app_env = dict(os.environ, MANPING_UI_MINI_PLAYER="hover") if mini else None
            # Fallback when screen recording is unavailable: the app renders its own window
            # (no window shadow, and Liquid Glass may render flatter than on screen).
            snapshot = Path(temporary) / f"snapshot-{index}.png"
            if args.in_app_snapshot:
                try:
                    width, height = capture_in_app(argv, app, snapshot, destination, args.wait, env=app_env)
                    print(f"[{index}/{len(pages)}] {label}: {destination} (native {width}x{height}, quiet)", flush=True)
                except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                    failures.append(label)
                    print(f"[{index}/{len(pages)}] {label}: FAIL ({error})", flush=True)
                continue
            window_file = app.parent / "window-id"
            window_file.unlink(missing_ok=True)
            mini_file = app.parent / "mini-window-id"
            mini_file.unlink(missing_ok=True)
            argv += ["--ui-snapshot", str(snapshot), str(max(1, args.wait - 1))]
            process = subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=app_env)
            state_file = app.parent / f"capture-{process.pid}.state"
            try:
                deadline = time.monotonic() + 10
                while not window_file.exists():
                    if process.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError("window unavailable")
                    time.sleep(.1)
                # Quiet diagnostics order their own click-through window without stealing focus.
                # A normal launch may need activation to avoid a Stage Manager thumbnail.
                if "--ui-quiet" not in argv:
                    subprocess.run(["osascript", "-e", "tell application \"System Events\" to set frontmost of "
                        f"(first process whose unix id is {process.pid}) to true"],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                time.sleep(args.wait)
                if process.poll() is not None:
                    raise RuntimeError("app exited")
                if not state_file.exists() or state_file.read_text().strip() != "ready":
                    raise RuntimeError("authentication panel active; screenshot skipped")
                number = window_file.read_text().strip()
                subprocess.run(["swift", str(probe), number, str(process.pid)], env=env,
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
                captured = subprocess.run(["screencapture", "-x", "-o", "-l", number, str(destination)],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
                if not captured:
                    if not snapshot.exists():
                        raise RuntimeError("screen capture unavailable and no in-app snapshot")
                    destination.write_bytes(snapshot.read_bytes())
                    label += " (in-app snapshot)"
                width, height = struct.unpack(">II", destination.read_bytes()[16:24])
                if width < 700 or height < 500:
                    destination.unlink(missing_ok=True)
                    raise RuntimeError("window thumbnail captured; screenshot skipped")
                print(f"[{index}/{len(pages)}] {label}: {destination}", flush=True)
                if mini:
                    # The mini window is a separate panel; the main window above shows its placeholder.
                    if not mini_file.exists():
                        raise RuntimeError("mini window unavailable")
                    mini_number = mini_file.read_text().strip()
                    mini_destination = output / (re.sub(r"[^a-zA-Z0-9_-]", "-", label) + "-mini.png")
                    subprocess.run(["swift", str(probe), mini_number, str(process.pid)], env=env,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
                    subprocess.run(["screencapture", "-x", "-l", mini_number, str(mini_destination)],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
                    width, height = struct.unpack(">II", mini_destination.read_bytes()[16:24])
                    if width < 300 or height < 160:
                        mini_destination.unlink(missing_ok=True)
                        raise RuntimeError("mini window thumbnail captured; screenshot skipped")
                    print(f"[{index}/{len(pages)}] {label} 小窗: {mini_destination}", flush=True)
            except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                failures.append(label)
                print(f"[{index}/{len(pages)}] {label}: SKIP ({error})", flush=True)
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill(); process.wait()
                state_file.unlink(missing_ok=True)
    if failures:
        print(f"截图失败：{len(failures)} 页；请检查对应日志与构建状态。", flush=True)
    else:
        print("截图已生成；请逐页确认实网内容、空状态与错误状态。", flush=True)
    return 1 if failures else 0

if __name__ == "__main__":
    raise SystemExit(main())
