#!/usr/bin/env bash
# Build and run the coffee-brewer backend: spawns MediaMTX, the simulator,
# HTTP UI, and the Godot renderer (which feeds ffmpeg → RTMP → HLS).
# Ctrl-C stops everything, including the Godot child process.
#
# Usage:
#   ./run.sh             # full demo: backend + Godot camera + HLS video
#   ./run.sh --no-godot  # backend only: sim + UI + Modbus, no Godot/video
set -euo pipefail
cd "$(dirname "$0")/../backend"

ARGS=(-start-ready)
case "${1:-}" in
"")
	;;
--no-godot)
	ARGS+=(-spawn-godot=false -video=false)
	;;
*)
	echo "usage: $0 [--no-godot]" >&2
	exit 2
	;;
esac
exec go run . "${ARGS[@]}"
