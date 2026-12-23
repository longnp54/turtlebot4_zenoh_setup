#!/usr/bin/env bash
# Runs ONE zenoh-bridge-ros2dds process per robot (isolated fault domain): restarting or
# redeploying one robot's bridge no longer disturbs the other robots' odom/scan (2026-12-17,
# robot3 redeploy stalled robot1+robot5 odom for ~6 min while sharing one process).
#
# Usage:
#   tb                  # connect to every robot in the list below
#   tb robot1 robot3    # connect only to these robots (use this when others are using the rest)
set -euo pipefail

# USER INPUT: one line per robot, "<namespace> <IP>". Add, remove or change robots HERE only.
# The R1-R4 notes are formation positions in the lab's pallet project; other projects can ignore them.
ROBOTS=(
  "robot1 10.11.63.171"   # R1 front-right
  "robot2 10.11.63.172"   # R2 front-left
  "robot3 10.11.63.173"   # R3 rear-left
  "robot4 10.11.63.174"
  "robot5 10.11.63.175"   # R4 rear-right
)

# Keep only the robots named on the command line (no names = all robots).
if [[ $# -gt 0 ]]; then
  SELECTED=()
  for want in "$@"; do
    found=""
    for robot in "${ROBOTS[@]}"; do
      if [[ "${robot%% *}" == "$want" ]]; then found="$robot"; fi
    done
    if [[ -z "$found" ]]; then
      echo "[tb] ERROR: '$want' is not in the ROBOTS list. Available: ${ROBOTS[*]%% *}" >&2
      exit 1
    fi
    # Naming a robot twice must not start two bridges for it.
    if [[ " ${SELECTED[*]%% *} " != *" $want "* ]]; then SELECTED+=("$found"); fi
  done
  ROBOTS=("${SELECTED[@]}")
fi

# Bridge config for one robot: $1 = namespace, $2 = IP.
# Route ONLY /<namespace>/...: every laptop interface routed to a robot becomes a DDS entity
# on its USB link that the Create 3 must discover (on 2026-12-03 ~170 laptop service routes
# froze a Create 3). An empty list would mean "allow all", so servers match nothing.
config() {
  cat <<EOF
{
  mode: "peer",
  listen: { endpoints: ["tcp/127.0.0.1:0"] },
  connect: { endpoints: ["tcp/$2:7447"] },
  transport: {
    unicast: { compression: { enabled: true } },
    link: { rx: { buffer_size: 4194304 } }
  },
  // Connect only to the robot above, never to routers learned from it.
  scouting: {
    multicast: { enabled: false },
    gossip: { enabled: false }
  },
  plugins: {
    ros2dds: {
      domain: 0,
      allow: {
        publishers: ["^/$1/.*\$"],
        subscribers: ["^/$1/.*\$"],
        service_clients: ["^/$1/.*\$"],
        action_clients: ["^/$1/.*\$"],
        service_servers: ["^\$"],
        action_servers: ["^\$"]
      }
    }
  }
}
EOF
}

TMP="$(mktemp -d)"
PIDS=()

cleanup() {
  trap - INT TERM EXIT
  echo "[tb] stopping all per-robot bridges..."
  for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup INT TERM EXIT

for robot in "${ROBOTS[@]}"; do
  read -r name ip <<<"$robot"
  echo "[tb] starting bridge for $name ($ip)"
  config "$name" "$ip" >"$TMP/$name.json5"
  zenoh-bridge-ros2dds -c "$TMP/$name.json5" &
  PIDS+=("$!")
done

wait
