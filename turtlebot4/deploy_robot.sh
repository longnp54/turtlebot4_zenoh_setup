#!/usr/bin/env bash
set -euo pipefail

# USER INPUT:
#   Arg 1 = Robot IP address on your Wi-Fi LAN
#   Arg 2 = Robot namespace (optional), e.g. /robot, /robot4, /robot5
# Example:
#   ./deploy_robot.sh 10.11.57.175 /robot5
if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "Usage: $0 <IP_ROBOT> [ROBOT_NAMESPACE]"
  echo "Example: $0 10.11.57.175 /robot5"
  exit 1
fi

ROBOT_IP="$1"
ROBOT_NAMESPACE="${2:-/robot}"
if [[ ! "$ROBOT_NAMESPACE" =~ ^/[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
  echo "[ERROR] Namespace must be a single ROS name such as /robot5"
  exit 1
fi
REMOTE_USER="ubuntu"
REMOTE_HOST="${REMOTE_USER}@${ROBOT_IP}"
DEB_PATH="$HOME/zenoh-bridge-ros2dds_1.9.0_arm64.deb"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP_LOCAL_DIR="$(mktemp -d)"
TMP_REMOTE_DIR="/tmp/tb4_zenoh_setup"

cleanup() {
  rm -rf "$TMP_LOCAL_DIR"
}
trap cleanup EXIT

echo "[INFO] Preparing temporary deployment files"
cp "$SCRIPT_DIR/cyclonedds_rpi.xml" "$TMP_LOCAL_DIR/cyclonedds_rpi.xml"
cp "$SCRIPT_DIR/zenoh-bridge.service" "$TMP_LOCAL_DIR/zenoh-bridge.service"
cp "$SCRIPT_DIR/setup_network.sh" "$TMP_LOCAL_DIR/setup_network.sh"
cp "$SCRIPT_DIR/zenoh_rpi.json5" "$TMP_LOCAL_DIR/zenoh_rpi.json5"

sed "s|^export ROBOT_NAMESPACE=.*$|export ROBOT_NAMESPACE=\"${ROBOT_NAMESPACE}\"|" \
  "$SCRIPT_DIR/setup.bash" > "$TMP_LOCAL_DIR/setup.bash"

echo "[INFO] Copying files to ${REMOTE_HOST}"
ssh -o StrictHostKeyChecking=accept-new "$REMOTE_HOST" "mkdir -p $TMP_REMOTE_DIR"
scp "$TMP_LOCAL_DIR/cyclonedds_rpi.xml" "$REMOTE_HOST:$TMP_REMOTE_DIR/"
scp "$TMP_LOCAL_DIR/zenoh-bridge.service" "$REMOTE_HOST:$TMP_REMOTE_DIR/"
scp "$TMP_LOCAL_DIR/setup_network.sh" "$REMOTE_HOST:$TMP_REMOTE_DIR/"
scp "$TMP_LOCAL_DIR/setup.bash" "$REMOTE_HOST:$TMP_REMOTE_DIR/"
scp "$TMP_LOCAL_DIR/zenoh_rpi.json5" "$REMOTE_HOST:$TMP_REMOTE_DIR/"

if [[ -f "$DEB_PATH" ]]; then
  echo "[INFO] Found local Zenoh deb. Uploading package"
  scp "$DEB_PATH" "$REMOTE_HOST:~/"
else
  echo "[WARN] Deb package not found at $DEB_PATH"
fi

echo "[INFO] Running remote install and service setup"
# The install script is copied and run with `ssh -t` so sudo can ask for the password
# (piping it through `bash -s` leaves sudo without a terminal).
cat > "$TMP_LOCAL_DIR/remote_install.sh" <<'EOF'
set -euo pipefail

if ! command -v zenoh-bridge-ros2dds >/dev/null 2>&1; then
  if [[ -f "$HOME/$DEB_FILE" ]]; then
    echo "[INFO] Installing zenoh-bridge-ros2dds from deb"
    sudo dpkg -i "$HOME/$DEB_FILE" || sudo apt-get install -f -y
  else
    echo "[ERROR] zenoh-bridge-ros2dds is missing and deb package was not uploaded"
    exit 1
  fi
fi

sudo install -d -m 755 /etc/turtlebot4
sudo install -m 644 -o root -g root "$TMP_REMOTE_DIR/cyclonedds_rpi.xml" /etc/turtlebot4/cyclonedds_rpi.xml
sudo install -m 644 -o root -g root "$TMP_REMOTE_DIR/zenoh_rpi.json5" /etc/turtlebot4/zenoh_rpi.json5
sudo install -m 644 -o root -g root "$TMP_REMOTE_DIR/setup.bash" /etc/turtlebot4/setup.bash
sudo install -m 755 -o root -g root "$TMP_REMOTE_DIR/setup_network.sh" /usr/local/sbin/tb4_setup_network.sh
sudo install -m 644 -o root -g root "$TMP_REMOTE_DIR/zenoh-bridge.service" /etc/systemd/system/zenoh-bridge.service

echo "[INFO] Restarting zenoh-bridge whenever the Create 3 USB link comes back"
# A Create 3 reboot drops usb0; the bridge then re-creates its routes without
# removing the old ones and the laptop receives every message 2-3 times.
sudo tee /etc/NetworkManager/dispatcher.d/90-zenoh-usb0 >/dev/null <<'HOOK'
#!/bin/sh
[ "$1" = "usb0" ] && [ "$2" = "up" ] || exit 0
systemctl is-active --quiet zenoh-bridge.service || exit 0
logger -t zenoh-usb0 "usb0 up: restarting zenoh-bridge"
systemctl restart zenoh-bridge.service
HOOK
sudo chmod 755 /etc/NetworkManager/dispatcher.d/90-zenoh-usb0

echo "[INFO] Installing the /tf QoS check that runs after every zenoh-bridge start"
# The bridge creates ONE DDS reader per topic and copies its QoS from the first writer it
# discovers. /<ns>/tf has two writers: create3_repub (TRANSIENT_LOCAL) and
# robot_state_publisher (VOLATILE). If create3_repub wins, the reader is TRANSIENT_LOCAL,
# cannot match the VOLATILE writer, and the wheel / wheel_drop frames never leave the robot
# (RViz: "No transform from <ns>/wheel_drop_left"). zenoh-bridge-ros2dds 1.9.0 has no
# option to force a route QoS, so check and restart the bridge until the reader is VOLATILE.
sudo tee /usr/local/sbin/tb4_zenoh_tf_check.sh >/dev/null <<'CHECK'
#!/bin/bash
set +u
source /opt/ros/jazzy/setup.bash
source /etc/turtlebot4/setup.bash
log() { logger -t zenoh-tf-check "$*"; }
restarts=0
sleep 15  # let DDS discovery and the bridge routes settle
for attempt in $(seq 1 12); do
  info=$(timeout 30 ros2 topic info "$ROBOT_NAMESPACE/tf" -v --no-daemon 2>/dev/null)
  reader=$(awk '/Node name:/{n=$3} /Endpoint type:/{e=$3}
                /Durability:/{if (n=="zenoh_bridge_ros2dds" && e=="SUBSCRIPTION") print $2}' <<<"$info" | head -1)
  volatile_writers=$(awk '/Endpoint type:/{e=$3} /Durability:/{if (e=="PUBLISHER" && $2=="VOLATILE") c++} END{print c+0}' <<<"$info")
  if [[ "$reader" == "VOLATILE" ]]; then
    log "OK: bridge reader on $ROBOT_NAMESPACE/tf is VOLATILE (bridge restarts needed: $restarts)"
    exit 0
  fi
  if [[ "$reader" == "TRANSIENT_LOCAL" && "$volatile_writers" -gt 0 ]]; then
    if (( restarts >= 5 )); then
      log "GIVING UP after $restarts restarts: reader on $ROBOT_NAMESPACE/tf is still TRANSIENT_LOCAL"
      exit 1
    fi
    restarts=$((restarts + 1))
    log "reader on $ROBOT_NAMESPACE/tf is TRANSIENT_LOCAL: wheel frames are lost, restarting zenoh-bridge ($restarts/5)"
    systemctl restart zenoh-bridge.service
    sleep 15
    continue
  fi
  sleep 10  # bridge or robot_state_publisher not up yet
done
log "could not verify the reader on $ROBOT_NAMESPACE/tf (reader='$reader')"
exit 1
CHECK
sudo chmod 755 /usr/local/sbin/tb4_zenoh_tf_check.sh
sudo tee /etc/systemd/system/zenoh-tf-check.service >/dev/null <<'UNIT'
[Unit]
Description=Check the zenoh-bridge /tf route QoS (TurtleBot 4 wheel frames)
After=zenoh-bridge.service

[Service]
Type=oneshot
# systemd sets no HOME for root services; ros2 then fails ("Failed to get logging directory").
Environment=HOME=/root
ExecStart=/usr/local/sbin/tb4_zenoh_tf_check.sh
UNIT

echo "[INFO] Configuring chrony for lab NTP server 10.11.48.1"
if ! command -v chronyc >/dev/null 2>&1 || [[ ! -f /etc/chrony/chrony.conf ]]; then
  echo "[ERROR] Install chrony and ensure /etc/chrony/chrony.conf exists before retrying"
  exit 1
fi
sudo timedatectl set-timezone Asia/Ho_Chi_Minh
sudo cp -a /etc/chrony/chrony.conf "/etc/chrony/chrony.conf.tb4-backup.$(date +%Y%m%d%H%M%S)"
sudo sed -i -E 's/^[[:space:]]*(pool|server)[[:space:]]+/# tb4-disabled: &/' /etc/chrony/chrony.conf
echo 'server 10.11.48.1 iburst prefer' | sudo tee -a /etc/chrony/chrony.conf >/dev/null
sudo systemctl restart chrony
if ! sudo chronyc makestep || ! chronyc waitsync 6 0 0 2; then
  echo "[WARN] Chrony has not confirmed synchronization; inspect chronyc sources -v and tracking"
fi
chronyc sources -v || true

echo "[INFO] Installing RPLIDAR udev rule"
echo 'KERNEL=="ttyUSB*", ATTRS{idVendor}=="10c4", ATTRS{idProduct}=="ea60", MODE:="0666", GROUP:="dialout", SYMLINK+="rplidar"' | sudo tee /etc/udev/rules.d/99-rplidar.rules >/dev/null
sudo udevadm control --reload-rules
sudo udevadm trigger --subsystem-match=tty
sudo udevadm settle
if [[ ! -e /dev/rplidar ]]; then
  echo "[WARN] /dev/rplidar missing; check the device USB ID and cable"
fi

sudo systemctl daemon-reload
sudo systemctl restart turtlebot4.service
sleep 5
sudo systemctl enable zenoh-bridge.service
sudo systemctl restart zenoh-bridge.service

echo "[INFO] Service states"
systemctl is-active turtlebot4.service
systemctl is-active zenoh-bridge.service

echo "[INFO] Listening ports"
sudo ss -tlnp | grep 7447 || true

echo "[INFO] Quick topic and timestamp check"
if [[ -f /opt/ros/jazzy/setup.bash ]]; then
  set +u # ROS setup scripts may reference unset variables.
  source /opt/ros/jazzy/setup.bash
fi
if [[ -f /etc/turtlebot4/setup.bash ]]; then
  source /etc/turtlebot4/setup.bash
fi
set -u
for topic in odom scan; do
  echo "[INFO] ${ROBOT_NAMESPACE}/${topic} header timestamp (up to 10 seconds)"
  timeout 10 ros2 topic echo "${ROBOT_NAMESPACE}/${topic}" --field header.stamp --once || \
    echo "[WARN] No ${topic} timestamp received; inspect topic and QoS"
done
echo "[INFO] Sequential timestamps alone do not establish clock synchronization"
timeout 5 ros2 topic hz "${ROBOT_NAMESPACE}/scan" || true

echo "[DONE] Robot deploy complete"
EOF
scp "$TMP_LOCAL_DIR/remote_install.sh" "$REMOTE_HOST:$TMP_REMOTE_DIR/"
ssh -t "$REMOTE_HOST" "ROBOT_NAMESPACE='$ROBOT_NAMESPACE' TMP_REMOTE_DIR='$TMP_REMOTE_DIR' DEB_FILE='$(basename "$DEB_PATH")' bash $TMP_REMOTE_DIR/remote_install.sh"

echo "[DONE] Deployment complete for $REMOTE_HOST"
echo "[NOTE] If robot IP changed, update the ROBOTS list in laptop/tb_all.sh"
