"""Command-line interface for Drive Auto-Sweep."""

from __future__ import annotations

import argparse
import shutil
import sys
from datetime import datetime
from pathlib import Path

from .backends import DriveApiBackend, DriveAppBackend, detect_drive_app
from .backends.drive_api import run_oauth_login
from .config import SweepConfig
from .manifest import SweepManifest
from .scheduler import (
    install_launch_agent,
    launch_agent_status,
    uninstall_launch_agent,
)
from .sweeper import convert_all_shortcuts, restore_item, run_sweep
from .utils import human_size


def _load_cfg(args: argparse.Namespace) -> SweepConfig:
    state_dir = Path(args.state_dir).expanduser() if getattr(args, "state_dir", None) else None
    return SweepConfig.load(state_dir=state_dir)


def _cmd_init(args: argparse.Namespace) -> int:
    cfg = _load_cfg(args)
    if args.watch:
        cfg.watch_paths = args.watch
    if args.days is not None:
        cfg.stale_days = args.days
    if args.backend:
        cfg.backend = args.backend
    if args.shortcut:
        cfg.shortcut_style = args.shortcut
    if args.drive_folder:
        cfg.drive_root_folder = args.drive_folder
    saved = cfg.save()
    print(f"Configuration saved to: {saved}")
    print(f"  Watch paths   : {', '.join(cfg.watch_paths)}")
    print(f"  Stale cutoff  : {cfg.stale_days} days ({cfg.stale_days / 7:.1f} weeks)")
    print(f"  Backend       : {cfg.backend}")
    print(f"  Shortcut style: {cfg.shortcut_style}")
    print(f"  Drive folder  : {cfg.drive_root_folder}")
    return 0


def _cmd_status(args: argparse.Namespace) -> int:
    cfg = _load_cfg(args)
    disk = shutil.disk_usage(Path.home())
    print("=== Local Storage ===")
    print(
        f"  Total: {human_size(disk.total)} | Used: {human_size(disk.used)} | "
        f"Free: {human_size(disk.free)}"
    )

    print("\n=== Configuration ===")
    print(f"  Config file   : {cfg.config_file} ({'exists' if cfg.config_file.exists() else 'defaults'})")
    print(f"  Watch paths   : {', '.join(cfg.watch_paths)}")
    print(f"  Stale cutoff  : {cfg.stale_days} days ({cfg.stale_days / 7:.1f} weeks)")
    print(f"  Backend       : {cfg.backend}")
    print(f"  Shortcut style: {cfg.shortcut_style}")

    print("\n=== Google Drive.app Integration ===")
    info = detect_drive_app()
    app_backend = DriveAppBackend(cfg, info=info)
    app_ok, app_msg = app_backend.is_ready()
    print(f"  Installed     : {info.installed}")
    print(f"  Running       : {info.running}")
    print(f"  Account email : {info.account_email or '(unknown)'}")
    print(f"  Mount point   : {info.mount_point or '(none)'}")
    print(f"  My Drive path : {info.my_drive_path or '(not mounted)'}")
    print(f"  IPC socket    : {info.shell_ipc_path or '(none)'} (active={info.ipc_socket_active})")
    print(f"  Status        : {'READY' if app_ok else 'NOT READY'} — {app_msg}")

    print("\n=== Google Drive API (OAuth2) ===")
    api_backend = DriveApiBackend(cfg)
    api_ok, api_msg = api_backend.is_ready()
    print(f"  Credentials   : {cfg.credentials_file} ({'found' if cfg.credentials_file.exists() else 'missing'})")
    print(f"  Token         : {cfg.token_file} ({'found' if cfg.token_file.exists() else 'missing'})")
    print(f"  Status        : {'READY' if api_ok else 'NOT READY'} — {api_msg}")

    manifest = SweepManifest(cfg.manifest_db)
    cnt, total_bytes = manifest.summary()
    print("\n=== Sweep Manifest ===")
    print(f"  Swept files   : {cnt} ({human_size(total_bytes)} offloaded)")

    sched = launch_agent_status()
    print("\n=== Background Schedule (launchd) ===")
    print(f"  Installed     : {sched['installed']} | Loaded: {sched['loaded']}")
    print(f"  Plist         : {sched['plist_path']}")
    return 0


def _cmd_auth(args: argparse.Namespace) -> int:
    cfg = _load_cfg(args)
    cred_path = Path(args.credentials).expanduser() if args.credentials else cfg.credentials_file
    if args.credentials and cred_path.resolve() != cfg.credentials_file.resolve():
        cfg.state_path.mkdir(parents=True, exist_ok=True)
        shutil.copy2(cred_path, cfg.credentials_file)
        cred_path = cfg.credentials_file
    run_oauth_login(cred_path, cfg.token_file)
    print(f"Authenticated successfully. Token saved to {cfg.token_file}")
    return 0


def _cmd_run(args: argparse.Namespace) -> int:
    cfg = _load_cfg(args)
    if args.watch:
        cfg.watch_paths = args.watch
    if args.days is not None:
        cfg.stale_days = args.days
    if args.backend:
        cfg.backend = args.backend
    if args.shortcut:
        cfg.shortcut_style = args.shortcut

    execute = bool(getattr(args, "execute", False))
    report = run_sweep(cfg, execute=execute, limit=args.limit)
    st = report.scan_stats
    mode = "EXECUTE" if execute else "DRY-RUN"

    print(f"=== Drive Auto-Sweep ({mode} | backend={report.backend_name}) ===")
    print(
        f"Scanned {st.scanned_files} items | Stale (> {cfg.stale_days}d): {len(report.candidates)} "
        f"({human_size(sum(c.size_bytes for c in report.candidates))}) | "
        f"Recent: {st.skipped_recent} | Excluded: {st.skipped_excluded} | "
        f"Small: {st.skipped_too_small} | Open: {st.skipped_open}"
    )

    if not report.candidates:
        print("No files eligible for sweeping.")
        return 0

    preview_limit = len(report.candidates) if args.verbose else min(25, len(report.candidates))
    print(f"\nShowing {preview_limit} of {len(report.candidates)} eligible files (largest first):")
    for cand in report.candidates[:preview_limit]:
        dt_str = datetime.fromtimestamp(cand.effective_last_used).strftime("%Y-%m-%d")
        print(f"  [{cand.age_days:5.1f}d | {dt_str} | {human_size(cand.size_bytes):>9}] {cand.path}")
    if len(report.candidates) > preview_limit:
        print(f"  ... and {len(report.candidates) - preview_limit} more (use --verbose to list all)")

    if not execute:
        print("\nDry-run complete. Re-run with `--execute` to sweep these files to Google Drive.")
        return 0

    print(f"\nSwept: {report.swept_count} files ({human_size(report.swept_bytes)})")
    if report.failures:
        print(f"Failures ({len(report.failures)}):")
        for fail in report.failures:
            print(f"  - {fail.path}: {fail.error}")
        return 1
    return 0


def _cmd_list(args: argparse.Namespace) -> int:
    cfg = _load_cfg(args)
    manifest = SweepManifest(cfg.manifest_db)
    records = manifest.list_swept(limit=args.limit)
    if not records:
        print("No currently swept files recorded in manifest.")
        return 0
    for rec in records:
        swept_dt = datetime.fromtimestamp(rec.swept_at).strftime("%Y-%m-%d")
        print(
            f"[{swept_dt} | {human_size(rec.size_bytes):>9} | {rec.backend}] "
            f"{rec.original_path}\n    shortcut -> {rec.shortcut_path}\n    drive    -> {rec.drive_url}"
        )
    return 0


def _cmd_restore(args: argparse.Namespace) -> int:
    cfg = _load_cfg(args)
    target = Path(args.target)
    restored = restore_item(cfg, target, keep_shortcut=args.keep_shortcut)
    print(f"Restored to: {restored}")
    return 0


def _cmd_convert(args: argparse.Namespace) -> int:
    cfg = _load_cfg(args)
    target_style = args.shortcut or cfg.shortcut_style
    if args.shortcut:
        cfg.shortcut_style = args.shortcut
        cfg.save()
    converted, errors = convert_all_shortcuts(cfg, new_style=target_style)
    print(f"Converted/updated {converted} shortcuts to '{target_style}'.")
    for err in errors:
        print(f"  - {err}")
    return 1 if errors else 0


def _cmd_schedule(args: argparse.Namespace) -> int:
    cfg = _load_cfg(args)
    if args.action == "install":
        interval = args.hours * 3600
        plist = install_launch_agent(cfg, interval_seconds=interval, execute=not args.dry_run)
        print(f"Installed LaunchAgent at {plist} (every {args.hours}h, dry_run={args.dry_run})")
        return 0
    if args.action == "uninstall":
        removed = uninstall_launch_agent()
        print("Uninstalled LaunchAgent." if removed else "LaunchAgent was not installed.")
        return 0
    status = launch_agent_status()
    print(
        f"Label: {status['label']} | Installed: {status['installed']} | "
        f"Loaded: {status['loaded']} | Path: {status['plist_path']}"
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="drive-sweep",
        description="Auto-sweep locally unused files (>8 weeks) to Google Drive with local shortcuts.",
    )
    parser.add_argument("--state-dir", help="Custom state directory (default: ~/.drive-autosweep)")
    sub = parser.add_subparsers(dest="command", required=True)

    p_init = sub.add_parser("init", help="Create or update configuration")
    p_init.add_argument("--watch", nargs="+", help="Folders to watch (e.g. ~/Desktop ~/Downloads)")
    p_init.add_argument("--days", type=int, help="Inactivity threshold in days (default: 56)")
    p_init.add_argument("--backend", choices=["auto", "drive_api", "drive_app"])
    p_init.add_argument("--shortcut", choices=["webloc", "glink", "symlink"])
    p_init.add_argument("--drive-folder", help="Root folder name in Google Drive")
    p_init.set_defaults(func=_cmd_init)

    p_status = sub.add_parser("status", help="Inspect disk space, Google Drive.app, and API readiness")
    p_status.set_defaults(func=_cmd_status)

    p_auth = sub.add_parser("auth", help="Authenticate with Google Drive REST API (OAuth2 PKCE)")
    p_auth.add_argument("--credentials", help="Path to Google Cloud Desktop OAuth credentials.json")
    p_auth.set_defaults(func=_cmd_auth)

    for cmd_name in ("scan", "run"):
        p_run = sub.add_parser(
            cmd_name,
            help="Scan stale files (dry-run by default; pass --execute to sweep)",
        )
        p_run.add_argument("--watch", nargs="+", help="Override watch paths for this run")
        p_run.add_argument("--days", type=int, help="Override inactivity days (default: 56)")
        p_run.add_argument("--backend", choices=["auto", "drive_api", "drive_app"])
        p_run.add_argument("--shortcut", choices=["webloc", "glink", "symlink"])
        p_run.add_argument("--limit", type=int, help="Max number of files to process")
        p_run.add_argument("--verbose", action="store_true", help="List all matching files")
        if cmd_name == "run":
            p_run.add_argument("--execute", action="store_true", help="Actually sweep files to Drive")
        p_run.set_defaults(func=_cmd_run)

    p_list = sub.add_parser("list", help="List swept files tracked in manifest")
    p_list.add_argument("--limit", type=int, default=50)
    p_list.set_defaults(func=_cmd_list)

    p_restore = sub.add_parser("restore", help="Restore a swept file back to its original path")
    p_restore.add_argument("target", help="Original file path or shortcut path")
    p_restore.add_argument("--keep-shortcut", action="store_true", help="Keep shortcut after restoring")
    p_restore.set_defaults(func=_cmd_restore)

    p_convert = sub.add_parser("convert", help="Convert all existing swept shortcuts to the selected style")
    p_convert.add_argument("--shortcut", choices=["webloc", "glink", "symlink"])
    p_convert.set_defaults(func=_cmd_convert)

    p_sched = sub.add_parser("schedule", help="Manage macOS launchd automatic background sweep")
    p_sched.add_argument("action", choices=["install", "uninstall", "status"])
    p_sched.add_argument("--hours", type=int, default=24, help="Run interval in hours (default: 24)")
    p_sched.add_argument("--dry-run", action="store_true", help="Schedule dry-run instead of --execute")
    p_sched.set_defaults(func=_cmd_schedule)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except Exception as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
