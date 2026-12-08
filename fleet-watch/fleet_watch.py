#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""fleet-watch: read-only fleet health watcher.

Collects a state "passport" from every host over SSH, compares it with the
previous state and the configured thresholds, and prints a Telegram message
ONLY when something changed for the worse (or came back). Silent otherwise.

Design:
  * nothing is installed on the servers; SSH is the only channel;
  * alert = transition OK -> problem, reminder every REMINDER_H hours,
    recovery message when the check returns to OK;
  * first run only records the baseline and stays silent (except for
    unreachable hosts);
  * the Telegram token is NOT here: the caller (Hermes cron, no_agent)
    delivers stdout to the chat.
"""

from __future__ import annotations

import csv
import json
import os
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime

BASE = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.environ.get("FLEET_WATCH_CONFIG") or os.path.join(BASE, "config.json")

REMOTE_LIGHT = r"""
set -u
echo "HOST=$(hostname 2>/dev/null)"
echo "UPTIME=$(cut -d. -f1 /proc/uptime)"
echo "LOAD=$(cut -d' ' -f1 /proc/loadavg)"
echo "CORES=$(nproc)"
echo "DISK=$(df -P / | awk 'NR==2{gsub("%","",$5);print $5}')"
echo "MEMAVAIL=$(free -m | awk '/^Mem:/{printf "%d", $7*100/$2}')"
echo "FAILED=$(systemctl list-units --state=failed --no-legend 2>/dev/null | wc -l)"
echo "FAILEDLIST=$(systemctl list-units --state=failed --no-legend 2>/dev/null | awk '{print $1}' | paste -sd, -)"
for s in ssh fail2ban ufw tailscaled cron; do echo "SVC_$s=$(systemctl is-active $s 2>/dev/null || true)"; done
echo "END=1"
"""

# "Heavy" block: SSH keys, sshd policy, outbound route, external IP and a 5-second
# steal sample. Run every heavy_every_min minutes instead of on every 5-minute tick.
REMOTE_HEAVY = r"""
echo "AKH=$(sha256sum /root/.ssh/authorized_keys 2>/dev/null | cut -d' ' -f1)"
echo "AKF=$(lsattr /root/.ssh/authorized_keys 2>/dev/null | awk '{print $1}')"
echo "SSHD=$(sshd -T 2>/dev/null | grep -iE '^(passwordauthentication|permitrootlogin) ' | sort | paste -sd';' -)"
echo "ROUTE_SRC=$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9a-fA-F:.]*\).*/\1/p' | head -1)"
echo "EXTIP=$(curl -4 -s --max-time 6 https://ifconfig.io 2>/dev/null | head -c 40)"
st1=$(awk '/^cpu /{print $9}' /proc/stat); tt1=$(awk '/^cpu /{s=0;for(i=2;i<=NF;i++)s+=$i;print s}' /proc/stat)
sleep 5
st2=$(awk '/^cpu /{print $9}' /proc/stat); tt2=$(awk '/^cpu /{s=0;for(i=2;i<=NF;i++)s+=$i;print s}' /proc/stat)
echo "STEAL=$(awk -v a="$st1" -v b="$st2" -v t="$((tt2-tt1))" 'BEGIN{ if (t <= 0) { print 0 } else { printf "%d", 100*(b-a)/t } }')"
echo "END=1"
"""


def load_config() -> dict:
    with open(CONFIG_PATH, "r", encoding="utf-8") as fh:
        return json.load(fh)


def read_state(path: str) -> dict:
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {"hosts": {}}


def write_state(path: str, state: dict) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(state, fh, ensure_ascii=False, indent=1, sort_keys=True)
    os.replace(tmp, path)


def collect(host: dict, ssh: dict, heavy: bool = True) -> tuple[dict, str | None]:
    """Run the remote passport script. Returns (values, error).

    One long-lived master per host (ControlMaster/ControlPersist) so the 5-minute
    ticks do not open a new authenticated session every time; on any control-master
    trouble the call falls back to a direct connection instead of reporting a fault.
    """
    payload = REMOTE_LIGHT + (REMOTE_HEAVY if heavy else "")
    sockdir = os.path.join(BASE, "state")
    os.makedirs(sockdir, exist_ok=True)
    ctl = [
        "-o", "ControlMaster=auto",
        "-o", "ControlPath=" + os.path.join(sockdir, "cm-%h-%p"),
        "-o", "ControlPersist=600",
    ]
    args = [
        "ssh",
        "-F", ssh["config"],
        "-i", ssh["key"],
        "-o", "UserKnownHostsFile=" + ssh["known_hosts"],
        "-o", "StrictHostKeyChecking=no",
        "-o", "IdentitiesOnly=yes",
        "-o", "BatchMode=yes",
        "-o", "LogLevel=ERROR",
        "-o", "ConnectTimeout=%d" % int(ssh.get("timeout", 8)),
        "-p", str(host.get("port", 22)),
        host["alias"],
        "bash -s",
    ]

    def run(argv: list[str]) -> subprocess.CompletedProcess:
        return subprocess.run(argv, input=payload.encode("utf-8"), capture_output=True,
                              text=False, timeout=int(ssh.get("timeout", 8)) + 25)

    attempts = [args]
    no_ctl = ["-o", "ControlMaster=no", "-o", "ControlPath=none"]
    idx = args.index("-p")
    attempts.append(args[:idx] + no_ctl + args[idx:])

    proc = None
    last_exc = None
    for argv in attempts:
        try:
            proc = run(argv)
        except subprocess.TimeoutExpired:
            last_exc = "timeout"
            continue
        except OSError as exc:
            last_exc = str(exc)
            continue
        text_err = (proc.stderr or b"").decode("utf-8", "replace").lower()
        if proc.returncode != 0 and ("control master" in text_err or "control socket" in text_err):
            last_exc = text_err.strip().splitlines()[-1] if text_err.strip() else "control master"
            continue
        break
    if proc is None:
        return {}, str(last_exc)

    out = (proc.stdout or b"").decode("utf-8", "replace")
    err = (proc.stderr or b"").decode("utf-8", "replace")
    values = {}
    for line in out.splitlines():
        line = line.strip()
        if "=" in line:
            key, _, val = line.partition("=")
            values[key] = val
    if proc.returncode != 0 or values.get("END") != "1":
        detail = (err.strip().splitlines() or ["ssh exit %d" % proc.returncode])[-1]
        return {}, detail[:160]
    return values, None


def num(values: dict, key: str, default: int = 0) -> int:
    try:
        return int(values.get(key, "").strip() or default)
    except ValueError:
        return default


def compact_flags(value: str) -> str:
    """lsattr flags: collapse runs of '-' so `----i---------e-------` becomes `-i-e-`."""
    out: list[str] = []
    for ch in value:
        if ch == "-" and out and out[-1] == "-":
            continue
        out.append(ch)
    return "".join(out)


def evaluate(host: dict, values: dict, prev: dict, cfg: dict, heavy: bool = True) -> list[dict]:
    """Return a list of {id, bad, text, value} for one reachable host."""
    th = cfg["thresholds"]
    items: list[dict] = []

    disk = num(values, "DISK")
    if disk:
        items.append({
            "id": "disk", "bad": disk >= th["disk_pct"],
            "text": "диск / %d%% (порог %d%%)" % (disk, th["disk_pct"]),
            "value": disk,
        })

    mem = num(values, "MEMAVAIL")
    if mem:
        items.append({
            "id": "mem", "bad": mem <= th["mem_avail_pct"],
            "text": "свободной памяти %d%% (порог %d%%)" % (mem, th["mem_avail_pct"]),
            "value": mem,
        })

    load = 0.0
    try:
        load = float(values.get("LOAD", "0").strip() or 0)
    except ValueError:
        pass
    cores = num(values, "CORES", 1) or 1
    limit = cores * float(th["load_factor"])
    if load:
        items.append({
            "id": "load", "bad": load > limit,
            "text": "load %.2f при %d vCPU (порог %.1f)" % (load, cores, limit),
            "value": round(load, 2),
        })

    if heavy:
        steal = num(values, "STEAL")
        items.append({
            "id": "steal", "bad": steal >= th["steal_pct"],
            "text": "steal %d%% (порог %d%%)" % (steal, th["steal_pct"]),
            "alarm": "steal %d%% — гипервизор не отдаёт CPU (порог %d%%)" % (steal, th["steal_pct"]),
            "value": steal,
        })

    failed = num(values, "FAILED")
    if failed:
        names = values.get("FAILEDLIST", "")
        items.append({
            "id": "failed_units", "bad": failed > 0,
            "text": "упавших юнитов %d: %s" % (failed, names[:120]),
            "value": names,
        })

    for svc in host.get("services", []):
        state = values.get("SVC_" + svc, "unknown")
        if state == "unknown":
            continue
        items.append({
            "id": "svc:" + svc, "bad": state != "active",
            "text": "служба %s: %s" % (svc, state),
            "value": state,
        })

    # --- change detectors (compared to the previous observed value) ---
    if heavy:
      for check_id, vkey, label, verb in (
        ("ak_hash", "AKH", "authorized_keys", "изменился"),
        ("ak_flags", "AKF", "флаги ключей", "изменились"),
        ("sshd", "SSHD", "sshd-вход", "изменился"),
        ("route_src", "ROUTE_SRC", "src маршрута", "изменился"),
        ("ext_ip", "EXTIP", "внешний IP", "изменился"),
      ):
        cur = (values.get(vkey) or "").strip()
        if not cur or cur == "unknown":
            continue
        old = (prev.get(check_id) or {}).get("value")
        if check_id == "ak_flags":
            cur = compact_flags(cur)
            if isinstance(old, str):
                old = compact_flags(old)
        if old is None or old == "":
            items.append({"id": check_id, "bad": False, "text": "", "value": cur, "baseline": True, "label": label})
            continue
        if cur != old:
            items.append({
                "id": check_id, "bad": True,
                "text": "%s %s: было %s, стало %s" % (label, verb, str(old)[:24], cur[:24]),
                "value": cur, "label": label,
            })
        else:
            items.append({"id": check_id, "bad": False, "text": "", "value": cur, "label": label})
    return items


def append_csv(path: str, row: list) -> None:
    folder = os.path.dirname(path)
    if folder:
        os.makedirs(folder, exist_ok=True)
    new_file = not os.path.exists(path)
    with open(path, "a", newline="", encoding="utf-8") as fh:
        writer = csv.writer(fh)
        if new_file:
            writer.writerow(["ts", "host", "steal_pct", "load1", "disk_pct", "mem_avail_pct"])
        writer.writerow(row)


def main() -> int:
    cfg = load_config()
    state_path = os.path.join(BASE, cfg.get("state_file", "state/state.json"))
    csv_path = os.path.join(BASE, cfg.get("csv_file", "state/steal.csv"))
    reminder_s = int(cfg.get("reminder_hours", 6)) * 3600
    hyst = max(1, int(cfg.get("hysteresis", 2)))
    state = read_state(state_path)
    now = time.time()

    meta = state.setdefault("meta", {})
    heavy_every = max(0, int(cfg.get("heavy_every_min", 15))) * 60
    last_heavy = float(meta.get("last_heavy") or 0)
    heavy = heavy_every == 0 or last_heavy == 0 or (now - last_heavy) >= heavy_every - 60
    if heavy:
        meta["last_heavy"] = now

    # monthly rotation of the steal/load series
    month = datetime.fromtimestamp(now).strftime("%Y-%m")
    if meta.get("csv_month") not in (None, month) and os.path.exists(csv_path):
        os.replace(csv_path, csv_path[:-4] + "-" + str(meta["csv_month"]) + ".csv")
    meta["csv_month"] = month

    hosts = cfg["hosts"]
    ssh = cfg["ssh"]
    results: dict[str, tuple[dict, str | None]] = {}
    with ThreadPoolExecutor(max_workers=min(10, len(hosts))) as pool:
        futures = {pool.submit(collect, h, ssh, heavy): h for h in hosts}
        for fut, host in futures.items():
            results[host["alias"]] = fut.result()

    lines: list[str] = []
    for host in hosts:
        name = host["name"]
        values, err = results[host["alias"]]
        hstate = state["hosts"].setdefault(name, {"checks": {}, "meta": {}})
        checks = hstate["checks"]

        if err:
            entry = checks.setdefault("reach", {"bad": False, "since": now, "notif": 0})
            if not entry["bad"]:
                lines.append("🚨 %s: SSH не отвечает (%s)" % (name, err))
                entry.update(bad=True, since=now, notif=now)
            elif now - entry["notif"] >= reminder_s:
                lines.append("⏰ %s: всё ещё недоступен (с %s)" % (
                    name, datetime.fromtimestamp(entry["since"]).strftime("%d.%m %H:%M")))
                entry["notif"] = now
            continue

        entry = checks.get("reach")
        if entry and entry.get("bad"):
            lines.append("✅ %s: SSH снова отвечает" % name)
        checks["reach"] = {"bad": False, "since": now, "notif": 0}
        if heavy:
            append_csv(csv_path, [
                datetime.fromtimestamp(now).isoformat(timespec="seconds"), name,
                num(values, "STEAL"), (values.get("LOAD") or "").strip(),
                num(values, "DISK"), num(values, "MEMAVAIL"),
            ])

        # reboot hint (uptime went backwards)
        uptime = num(values, "UPTIME")
        prev_uptime = hstate["meta"].get("uptime")
        if prev_uptime and uptime and uptime < prev_uptime - 30:
            lines.append("🔄 %s: был ребут (uptime %d мин)" % (name, uptime // 60))
        hstate["meta"]["uptime"] = uptime
        hstate["meta"]["seen"] = now

        for item in evaluate(host, values, checks, cfg, heavy):
            cid = item["id"]
            prev = checks.get(cid, {"bad": False})
            if item.get("baseline"):
                checks[cid] = {"bad": False, "since": now, "notif": 0, "streak": 0,
                               "value": item["value"], "label": item.get("label")}
                continue
            cur_bad = bool(item["bad"])
            was_bad = bool(prev.get("bad"))
            streak = prev.get("streak", 0) + 1 if cur_bad != was_bad else 0
            alarm = item.get("alarm") or item["text"]
            if was_bad and not cur_bad and streak >= hyst:
                lines.append("✅ %s: %s — снова в норме" % (name, item["text"] or (prev.get("label") or cid)))
                checks[cid] = {"bad": False, "since": now, "notif": 0, "streak": 0,
                               "value": item["value"], "label": item.get("label") or prev.get("label")}
                continue
            if not was_bad and cur_bad and streak >= hyst:
                lines.append("🚨 %s: %s" % (name, alarm))
                checks[cid] = {"bad": True, "since": now, "notif": now, "streak": 0,
                               "value": item["value"], "label": item.get("label") or prev.get("label")}
                continue
            # steady state, or not enough consecutive disagreements yet
            checks[cid] = dict(prev, value=item["value"], streak=streak,
                               label=item.get("label") or prev.get("label"),
                               since=prev.get("since", now))
            if was_bad and cur_bad and now - prev.get("notif", 0) >= reminder_s:
                lines.append("⏰ %s: %s (с %s)" % (
                    name, alarm, datetime.fromtimestamp(prev.get("since", now)).strftime("%d.%m %H:%M")))
                checks[cid]["notif"] = now

    write_state(state_path, state)

    if not lines:
        return 0
    print(datetime.fromtimestamp(now).strftime("%d.%m %H:%M"))
    for line in lines:
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main())