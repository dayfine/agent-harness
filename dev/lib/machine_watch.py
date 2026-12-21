#!/usr/bin/env python3
# harness: reusable
"""The program behind machine-watch.sh: who uses the machine, and what is wrong with it.

Reads the process table (ps), the load, memory and disk, and heavy-run.sh's jobs log. It keeps
nothing but a cache of folder sizes. The manual is the header of machine-watch.sh; the design is
docs/design/scarce-runs-and-meter.md, "The machine's own resources".
"""
import os
import re
import shutil
import subprocess
import sys
import time

HOME = os.path.expanduser("~")
STATE = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.join(HOME, ".local", "state"), "agent-harness")
PS_COLUMNS = "pid=,ppid=,pgid=,pcpu=,rss=,etime=,command="
ORPHAN_PATTERNS = r"\.claude/shell-snapshots/"   # a shell an agent CLI started
NO_SESSION = "(no session)"
USAGE_ERROR = 4


def setting(name, default):
    value = os.environ.get(name)
    return default if value is None or value == "" else value


def number(name, default):
    try:
        return float(setting(name, default))
    except ValueError:
        sys.stderr.write("machine-watch: %s must be a number\n" % name)
        sys.exit(USAGE_ERROR)


# ---------- the process table ----------

def etime_seconds(text):
    """ps's elapsed time, [[dd-]hh:]mm:ss, in seconds; 0 when it cannot be read."""
    match = re.match(r"^(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+)$", text.strip())
    if not match:
        return 0
    days, hours, minutes, seconds = (int(part or 0) for part in match.groups())
    return ((days * 24 + hours) * 60 + minutes) * 60 + seconds


def parse_ps(text):
    """Rows of `ps -Ao pid=,ppid=,pgid=,pcpu=,rss=,etime=,command=`; a line that does not fit is passed over."""
    procs = []
    for line in text.splitlines():
        parts = line.split(None, 6)
        if len(parts) < 7:
            continue
        try:
            procs.append({"pid": int(parts[0]), "ppid": int(parts[1]), "pgid": int(parts[2]),
                          "cpu": float(parts[3].replace(",", ".")), "rss": int(parts[4]) * 1024,
                          "seconds": etime_seconds(parts[5]), "command": parts[6]})
        except ValueError:
            continue
    return procs


def by_owner(procs, sessions):
    """Processor and memory per agent session. sessions is {pid: label}; a process belongs to the
    nearest session above it, the session's own process included, and to NO_SESSION when there is
    none. Returns [(label, cpu percent, memory bytes, processes)], the heaviest first."""
    parent = {proc["pid"]: proc["ppid"] for proc in procs}
    totals = {}
    for proc in procs:
        pid, label, hops = proc["pid"], NO_SESSION, 0
        while pid in parent and hops < 64:
            if pid in sessions:
                label = sessions[pid]
                break
            pid, hops = parent[pid], hops + 1
        cpu, rss, count = totals.get(label, (0.0, 0, 0))
        totals[label] = (cpu + proc["cpu"], rss + proc["rss"], count + 1)
    return sorted(((label,) + totals[label] for label in totals), key=lambda row: (-row[1], row[0]))


def signature(command):
    """What several copies of one runaway have in common: the command without its numbers."""
    return re.sub(r"\d+", "N", " ".join(command.split()))[:120]


def find_orphans(procs, patterns, job_groups, min_cpu, min_seconds):
    """Processes with no parent that an agent's shell or the heavy-job launcher started, and that
    have been busy for a while. patterns is a regex over the command line; job_groups is the set
    of process groups of heavy jobs whose launcher is gone. Returns one finding per group of
    like processes: {signature, pids, cpu, seconds (the oldest), launched (by heavy-run.sh)}."""
    matcher = re.compile(patterns) if patterns else None
    found = {}
    for proc in procs:
        launched = proc["pgid"] in job_groups
        if not launched and (proc["ppid"] != 1 or not matcher or not matcher.search(proc["command"])):
            continue
        key = ("job %d" % proc["pgid"]) if launched else signature(proc["command"])
        item = found.setdefault(key, {"signature": key, "pids": [], "cpu": 0.0, "seconds": 0, "launched": launched,
                                      "command": proc["command"]})
        item["pids"].append(proc["pid"])
        item["cpu"] += proc["cpu"]
        item["seconds"] = max(item["seconds"], proc["seconds"])
    return sorted((item for item in found.values()
                   if item["launched"] or (item["cpu"] >= min_cpu and item["seconds"] >= min_seconds)),
                  key=lambda item: -item["cpu"])


# ---------- heavy-run.sh's jobs ----------

def open_jobs(path):
    """[{id, launcher, group, name, folder}] for jobs with an open line and no close line."""
    jobs, closed = {}, set()
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                cells = line.rstrip("\n").split("\t")
                if len(cells) < 9:
                    continue
                if cells[1] == "open":
                    try:
                        jobs[cells[2]] = {"id": cells[2], "launcher": int(cells[3]), "group": int(cells[4]),
                                          "name": cells[5], "folder": cells[6]}
                    except ValueError:
                        continue
                elif cells[1] == "close":
                    closed.add(cells[2])
    except OSError:
        return []
    return [jobs[job] for job in jobs if job not in closed]


def lost_groups(jobs, pids):
    """The process groups of open jobs whose launcher is not among the live pids."""
    return {job["group"] for job in jobs if job["group"] > 1 and job["launcher"] not in pids}


# ---------- the machine ----------

def memory(vm_stat=None, meminfo=None):
    """(total bytes, available bytes), from Linux's /proc/meminfo or macOS's vm_stat; None when
    neither can be read. Available on macOS counts free, inactive and speculative pages."""
    if meminfo is None and vm_stat is None:
        try:
            with open("/proc/meminfo", encoding="utf-8") as f:
                meminfo = f.read()
        except OSError:
            vm_stat = run(["vm_stat"])
    if meminfo:
        values = dict(re.findall(r"^(\w+):\s+(\d+) kB", meminfo, re.M))
        if "MemTotal" in values and "MemAvailable" in values:
            return int(values["MemTotal"]) * 1024, int(values["MemAvailable"]) * 1024
        return None
    if vm_stat:
        size = re.search(r"page size of (\d+) bytes", vm_stat)
        pages = {name: int(count) for name, count in re.findall(r"^Pages ([\w -]+):\s+(\d+)\.", vm_stat, re.M)}
        if size and pages:
            page = int(size.group(1))
            used = sum(pages.get(name, 0) for name in ("active", "wired down", "occupied by compressor"))
            available = sum(pages.get(name, 0) for name in ("free", "inactive", "speculative"))
            return (used + available) * page, available * page
    return None


def run(cmd, timeout=60):
    try:
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=timeout,
                              universal_newlines=True).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def budgets(text):
    """MACHINE_DISK_BUDGETS: one `FOLDER GIGABYTES` per line; [(folder, bytes)]."""
    rows = []
    for line in text.splitlines():
        parts = line.split("#")[0].rsplit(None, 1)
        if len(parts) == 2:
            try:
                rows.append((os.path.expanduser(parts[0].strip()), float(parts[1]) * 1e9))
            except ValueError:
                continue
    return rows


def folder_sizes(folders, now, max_age=3600):
    """{folder: bytes} by du, kept for an hour in the state folder: du over a large tree is slow."""
    cache_path, cache = os.path.join(STATE, "machine-du-cache.tsv"), {}
    try:
        with open(cache_path, encoding="utf-8") as f:
            for line in f:
                when, size, folder = line.rstrip("\n").split("\t", 2)
                if now - float(when) <= max_age:
                    cache[folder] = (float(when), int(size))
    except (OSError, ValueError):
        cache = {}
    for folder in folders:
        if folder not in cache and os.path.isdir(folder):
            out = run(["du", "-sk", folder], timeout=300).split()
            if out and out[0].isdigit():
                cache[folder] = (now, int(out[0]) * 1024)
    try:
        os.makedirs(STATE, exist_ok=True)
        with open(cache_path, "w", encoding="utf-8") as f:
            for folder, (when, size) in cache.items():
                f.write("%d\t%d\t%s\n" % (when, size, folder))
    except OSError:
        pass
    return {folder: cache[folder][1] for folder in folders if folder in cache}


def machine_findings(load, cores, mem, disk_free, sizes, limits, load_x, mem_floor_pct, disk_floor):
    """What is wrong with the machine itself: [(kind, key, text)]. load is the 5-minute average."""
    found = []
    if load is not None and cores and load >= load_x * cores:
        found.append(("load", "load", "load %.1f over 5 min on %d cores (%.1f times)" % (load, cores, load / cores)))
    if mem and mem[0] and 100.0 * mem[1] / mem[0] < mem_floor_pct:
        found.append(("memory", "memory", "memory: %s of %s available, under the %g%% floor"
                      % (size(mem[1]), size(mem[0]), mem_floor_pct)))
    if disk_free is not None and disk_free < disk_floor:
        found.append(("disk", "disk-free", "disk: %s free, under the %s floor" % (size(disk_free), size(disk_floor))))
    for folder, limit in limits:
        if folder in sizes and sizes[folder] > limit:
            found.append(("disk", "disk-" + re.sub(r"[^A-Za-z0-9]+", "-", folder).strip("-"),
                          "disk: %s holds %s, over its %s budget" % (folder, size(sizes[folder]), size(limit))))
    return found


# ---------- text ----------

def size(count):
    for unit, scale in (("G", 1e9), ("M", 1e6)):
        if count >= scale:
            return ("%.1f%s" if count < 10 * scale else "%.0f%s") % (count / scale, unit)
    return "%dK" % (count / 1e3)


def age(seconds):
    hours, minutes = divmod(int(seconds) // 60, 60)
    return "%dh%02dm" % (hours, minutes) if hours else "%dm" % minutes


def orphan_text(item):
    count = len(item["pids"])
    what = "heavy job, launcher gone" if item["launched"] else "no parent"
    text = "%d process%s, %s: %.0f%% cpu for %s: %s" % (count, "" if count == 1 else "es", what, item["cpu"],
                                                         age(item["seconds"]), item["command"][:100])
    fix = "sh dev/lib/heavy-run.sh reap" if item["launched"] else "kill " + " ".join(str(pid) for pid in item["pids"][:20])
    return text, fix


def session_labels():
    """{pid: label} of the live agent sessions, from the shared reader when it is beside this file."""
    try:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import agent_sessions
        live = agent_sessions.live_registry(agent_sessions.session_dirs()[1]) or {}
    except Exception:     # the reader is optional, and its sources are another program's internals
        return {}
    return {entry["pid"]: str(entry.get("name") or session[:8]) for session, entry in live.items()}


def main(argv):
    alert, top = "--alert" in argv, 8
    unknown = [arg for arg in argv if arg not in ("--alert", "--no-du")]
    if unknown:
        sys.stderr.write("machine-watch: unknown option %s (options: --alert, --no-du)\n" % unknown[0])
        return USAGE_ERROR
    now = float(setting("MACHINE_WATCH_NOW", time.time()))
    ps_file = setting("MACHINE_WATCH_PS", "")
    if ps_file:
        with open(ps_file, encoding="utf-8") as f:
            procs = parse_ps(f.read())
    else:
        procs = parse_ps(run(["ps", "-Ao", PS_COLUMNS]))
    jobs = open_jobs(os.path.join(setting("HEAVY_STATE", os.path.join(STATE, "heavy")), "jobs.tsv"))
    orphans = find_orphans(procs, setting("MACHINE_ORPHAN_PATTERNS", ORPHAN_PATTERNS),
                           lost_groups(jobs, {proc["pid"] for proc in procs}),
                           number("MACHINE_ORPHAN_CPU", 20), number("MACHINE_ORPHAN_MINUTES", 10) * 60)
    cores = os.cpu_count() or 1
    try:
        load = os.getloadavg()[1]
    except (OSError, AttributeError):
        load = None
    mem = memory()
    try:
        disk_free = shutil.disk_usage(HOME).free
    except OSError:
        disk_free = None
    limits = budgets(setting("MACHINE_DISK_BUDGETS", ""))
    sizes = {} if "--no-du" in argv else folder_sizes([folder for folder, _ in limits], now)
    wrong = machine_findings(load, cores, mem, disk_free, sizes, limits, number("MACHINE_LOAD_X", 1.5),
                             number("MACHINE_MEM_FREE_PCT", 5), number("MACHINE_DISK_FREE_GB", 20) * 1e9)
    if alert:
        return send_alerts(orphans, wrong, now)
    print("machine  load %s on %d cores, memory %s, disk %s free"
          % ("%.1f" % load if load is not None else "?", cores,
             "%d%% available" % (100.0 * mem[1] / mem[0]) if mem and mem[0] else "?",
             size(disk_free) if disk_free is not None else "?"))
    print("BY SESSION                        cpu      mem  procs")
    for label, cpu, rss, count in by_owner(procs, session_labels())[:top]:
        print("  %-28s %6.0f%% %8s %6d" % (label[:28], cpu, size(rss), count))
    print("ORPHANS (%d)" % len(orphans))
    for item in orphans:
        text, fix = orphan_text(item)
        print("  %s\n    fix: %s" % (text, fix))
    print("HEAVY JOBS open (%d)" % len(jobs))
    for job in jobs:
        print("  %s  %s  group %d  %s" % (job["id"], job["name"], job["group"], job["folder"]))
    print("WRONG (%d)" % len(wrong))
    for _, _, text in wrong:
        print("  " + text)
    for folder, limit in limits:
        if folder in sizes:
            print("  disk %s: %s of %s" % (folder, size(sizes[folder]), size(limit)))
    return 0


def send_alerts(orphans, wrong, now):
    """One push per finding and day. An orphan the launcher started is stopped first, by
    heavy-run.sh reap, and reported as done; any other is only reported."""
    here = os.path.dirname(os.path.abspath(__file__))
    notify = setting("MACHINE_WATCH_NOTIFY", os.path.join(here, "notify.sh"))
    day = time.strftime("%Y%m%d", time.localtime(now))
    sends = []
    if any(item["launched"] for item in orphans):
        reaped = run(["sh", os.path.join(here, "heavy-run.sh"), "reap"]).strip()
        if reaped:
            sends.append(("done", "machine-reap-%s-%d" % (day, int(now)), reaped.replace("\n", "; ")))
    for item in orphans:
        if not item["launched"]:
            text, fix = orphan_text(item)
            sends.append(("needs-you", "machine-orphan-%s-%d" % (day, min(item["pids"])), "%s. Fix: %s" % (text, fix)))
    for _, key, text in wrong:
        sends.append(("needs-you", "machine-%s-%s" % (key, day), text))
    for kind, key, text in sends:
        if not os.path.isfile(notify):
            print("machine-watch: not sent, no notify.sh: " + text)
            continue
        out = run(["sh", notify, "send", "--kind", kind, "--project", "machine", "--key", key, text])
        print(out.strip() or "machine-watch: notify.sh said nothing")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
