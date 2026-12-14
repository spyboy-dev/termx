#!/bin/bash
# List camera V4L2 nodes and what each offers. Safe with no camera:
# prints "no camera nodes" and exits 0. Output is meant to be sent
# back verbatim from the TermX guest.
set -uo pipefail

echo "== /dev/video* =="
ls -l /dev/video* 2>/dev/null || echo "no camera nodes"

shopt -s nullglob
NODES=(/dev/video*)
if [ "${#NODES[@]}" -eq 0 ]; then
	echo "V4L2_PROBE no camera nodes"
	exit 0
fi

if command -v v4l2-ctl >/dev/null; then
	for node in "${NODES[@]}"; do
		echo "== $node =="
		v4l2-ctl -d "$node" --all 2>&1 | head -n 120
		echo "-- formats $node --"
		v4l2-ctl -d "$node" --list-formats-ext 2>&1 | head -n 80
	done
else
	echo "v4l2-ctl not installed (apt install v4l-utils); node list only"
fi
echo "V4L2_PROBE done nodes=${#NODES[@]}"
