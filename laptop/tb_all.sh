#!/usr/bin/env bash
# Runs ONE zenoh-bridge-ros2dds process per robot (isolated fault domain): restarting or
# redeploying one robot's bridge no longer disturbs the other robots' odom/scan (2026-12-17,
# robot3 redeploy stalled robot1+robot5 odom for ~6 min while sharing one process).
set -euo pipefail

# USER INPUT: one line per robot, "<namespace> <IP>". Add, remove or change robots HERE only.
ROBOTS=(
  "robot1 10.11.63.171"   # R1 front-right
  "robot2 10.11.63.172"   # R2 front-left
  "robot3 10.11.63.173"   # R3 rear-left
  "robot5 10.11.63.175"   # R4 rear-right
)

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
