#!/bin/bash
# Opt-in, read-only snapshot. No heap dump, titles, paths, media or network.
set -euo pipefail
if [[ $# != 1 || ! "$1" =~ ^[0-9]+$ ]]; then
  echo "Usage: bash scripts/memory-snapshot.sh KLIK_PID" >&2
  exit 2
fi
pid="$1"
name="$(/bin/ps -p "$pid" -o comm=)"
if [[ "${name##*/}" != "Klik" ]]; then
  echo "PID is not a running Klik process" >&2
  exit 2
fi
printf "Klik memory snapshot (local only)\n"
/bin/date -u +"UTC %Y-%m-%dT%H:%M:%SZ"
/bin/ps -p "$pid" -o pid=,etime=,%cpu= | /usr/bin/awk '{print "pid=" $1, "elapsed=" $2, "cpuPercent=" $3}'
# Filter in memory: do not save raw vmmap output or request region contents.
/usr/bin/vmmap -summary "$pid" | /usr/bin/awk '/^Physical footprint/ {print; found=1} END {if (!found) exit 1}'
