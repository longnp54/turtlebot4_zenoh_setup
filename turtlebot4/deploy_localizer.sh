#!/usr/bin/env bash
set -euo pipefail

# Deploy and (re)start the per-robot localizer (multi_robot/src/pallet_localization) on ONE robot.
# Each robot runs its own EKF (odometry + scan-to-map ICP) on its Pi and publishes /<ns>/pose;
# the laptop only reads the result. Build in ~/pallet_ws, map in ~/pallet_map, settings in
# ~/pallet_localizer.env, log in ~/pallet_localizer.log. Runs as systemd service pallet-localizer.service
# (starts at boot, finds itself on the map; systemd stops old copies cleanly).
#
# FIRST TIME on a robot add --install (asks the sudo password once): installs pallet-localizer.service,
# a sudoers rule that lets ubuntu start/stop/restart ONLY that service without a password, and a drop-in
# zenoh-bridge.service.d/partof-turtlebot4.conf (PartOf=turtlebot4.service: restarting turtlebot4 restarts
# the bridge, so new odom/scan/tf publishers never leave stale duplicate routes). A drop-in, not the whole
# unit, because robots set up by older deploy_robot.sh lack zenoh-tf-check. Later runs need no password.
# Every localizer start also restarts zenoh-bridge (~3 s without Zenoh on that robot): the bridge keeps
# a route for every publisher it has ever seen, so without it each restart added one more copy of
# /<ns>/pose on the laptop.
#
# USER INPUT:
#   Arg 1 = Robot IP, Arg 2 = namespace (/robot1 ...), Args 3-5 (optional) = initial pose x y yaw[rad]
#   in the map, used for this start only. Without them (and after every reboot) the robot finds itself on
#   the map from its scan (branch-and-bound global search, pallet_localization/global_match.py); if the
#   place is ambiguous it waits for /<ns>/initialpose (2D Pose Estimate in RViz).
#   The log line "global search ... -> accepted" confirms.
# Example:
#   ./deploy_localizer.sh --install 10.11.63.171 /robot1     # first time
#   ./deploy_localizer.sh 10.11.63.171 /robot1
#   ./deploy_localizer.sh 10.11.63.171 /robot1 2.379 1.866 -1.5306
# range_correction comes from multi_robot's tb4_multi_robot/config/robots.yaml (the only copy).
INSTALL=0
if [[ "${1:-}" == "--install" ]]; then INSTALL=1; shift; fi
if [[ $# -ne 2 && $# -ne 5 ]]; then
  echo "Usage: $0 [--install] <IP_ROBOT> <ROBOT_NAMESPACE> [x y yaw]"
  exit 1
fi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROBOT_IP="$1"
NS="${2#/}"
MULTI_ROBOT="${MULTI_ROBOT:-$HOME/Documents/ROS/Projects/multi_robot}"
PKG="$MULTI_ROBOT/src/pallet_localization"
MAPS="$MULTI_ROBOT/src/tb4_multi_robot/maps"
ROBOTS_YAML="$MULTI_ROBOT/src/tb4_multi_robot/config/robots.yaml"
# All robots share one host key (same image); robots moved IPs, so verify against the known key.
SSH_OPTS=(-o ConnectTimeout=5 -o HostKeyAlias=10.11.57.175)
REMOTE="ubuntu@${ROBOT_IP}"
INIT="[]"
[[ $# -eq 5 ]] && INIT="[$3, $4, $5]"

RC=$(python3 - "$ROBOTS_YAML" "$NS" <<'EOF'
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1]))
r = [x for x in cfg['robots'] if x['namespace'] == sys.argv[2]]
if not r:
    sys.exit(f'{sys.argv[2]} not in robots.yaml')
print([float(v) for v in r[0].get('range_correction', [0.0, 1.0, 0.0])])
EOF
)
echo "[INFO] $NS @ $ROBOT_IP: range_correction $RC, initial pose $INIT"

ssh "${SSH_OPTS[@]}" "$REMOTE" 'mkdir -p ~/pallet_ws/src ~/pallet_map'
rsync -a --delete --exclude __pycache__ --exclude .pytest_cache -e "ssh ${SSH_OPTS[*]}" "$PKG" "$REMOTE:pallet_ws/src/"
rsync -a -e "ssh ${SSH_OPTS[*]}" "$MAPS/lab.yaml" "$MAPS/lab.pgm" "$REMOTE:pallet_map/"
echo "[INFO] building on the robot"
ssh "${SSH_OPTS[@]}" "$REMOTE" 'cd ~/pallet_ws && source /opt/ros/jazzy/setup.bash && nice colcon build --packages-select pallet_localization 2>&1 | tail -1'

# Settings read by the service at start. INIT is reset to [] right after the start, so a reboot
# always begins with the global search, never with a stale pose.
ssh -n "${SSH_OPTS[@]}" "$REMOTE" "printf 'NS=%s\\nRC=\"%s\"\\nINIT=\"%s\"\\n' '$NS' '$RC' '$INIT' > ~/pallet_localizer.env"

if [[ $INSTALL -eq 1 ]]; then
  echo "[INFO] installing pallet-localizer.service, its sudoers rule and the zenoh-bridge drop-in (sudo password)"
  scp -q "${SSH_OPTS[@]}" "$SCRIPT_DIR/pallet-localizer.service" "$REMOTE:/tmp/"
  ssh -t "${SSH_OPTS[@]}" "$REMOTE" 'set -e
    sudo install -m 644 -o root -g root /tmp/pallet-localizer.service /etc/systemd/system/pallet-localizer.service
    sudo install -d -m 755 /etc/systemd/system/zenoh-bridge.service.d
    printf "[Unit]\nPartOf=turtlebot4.service\n" | sudo tee /etc/systemd/system/zenoh-bridge.service.d/partof-turtlebot4.conf >/dev/null
    printf "%s\n" "ubuntu ALL=(root) NOPASSWD: /usr/bin/systemctl start pallet-localizer.service, /usr/bin/systemctl stop pallet-localizer.service, /usr/bin/systemctl restart pallet-localizer.service" > /tmp/pallet-localizer.sudoers
    sudo visudo -cf /tmp/pallet-localizer.sudoers
    sudo install -m 440 -o root -g root /tmp/pallet-localizer.sudoers /etc/sudoers.d/pallet-localizer
    sudo systemctl daemon-reload
    sudo systemctl enable pallet-localizer.service
    rm -f /tmp/pallet-localizer.service /tmp/pallet-localizer.sudoers'
elif ! ssh -n "${SSH_OPTS[@]}" "$REMOTE" 'test -f /etc/systemd/system/pallet-localizer.service && sudo -n -l /usr/bin/systemctl restart pallet-localizer.service >/dev/null 2>&1'; then
  echo "[ERROR] pallet-localizer.service is not installed on $ROBOT_IP: run once with --install"
  exit 1
fi

echo "[INFO] (re)starting the localizer service"
# Stop the service, then any copy left by the old manual start (setsid ... &): such a background
# `ros2 launch` ignores SIGINT, so use SIGTERM and finally SIGKILL. "[l]" keeps pkill off this command line.
ssh -n "${SSH_OPTS[@]}" "$REMOTE" "sudo -n /usr/bin/systemctl stop pallet-localizer.service; \
  pkill -TERM -f '[l]ocalizer.launch.py|[p]allet_localization/localizer ' || true; \
  for i in \$(seq 20); do pgrep -f '[p]allet_localization/localizer ' >/dev/null || break; sleep 0.5; done; \
  pkill -KILL -f '[l]ocalizer.launch.py|[p]allet_localization/localizer ' || true; \
  : > ~/pallet_localizer.log; sudo -n /usr/bin/systemctl start pallet-localizer.service; \
  sed -i 's/^INIT=.*/INIT=\"[]\"/' ~/pallet_localizer.env"
sleep 15
ssh -n "${SSH_OPTS[@]}" "$REMOTE" "n=\$(pgrep -fc '[p]allet_localization/localizer '); echo \"[INFO] localizer processes: \$n (must be 1)\"; \
  systemctl is-active pallet-localizer.service; grep -a -E 'localizer\\]|Error|Traceback' ~/pallet_localizer.log | tail -2" || true
echo "[INFO] done. Live log: ssh ${SSH_OPTS[*]} $REMOTE tail -f pallet_localizer.log"
