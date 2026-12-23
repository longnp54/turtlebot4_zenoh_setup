# TurtleBot4 Multi-Robot Zenoh Setup Guide

End-to-end setup and operation guide for controlling one or multiple **TurtleBot 4** robots from a single **Laptop (Ubuntu 24.04 + ROS 2 Jazzy)** over Wi-Fi using **Eclipse Zenoh** (`zenoh-bridge-ros2dds`).

## Architecture Overview

To prevent DDS multicast storms over Wi-Fi and isolate robot namespaces, DDS traffic is split into two isolated domains bridged by Zenoh over TCP:

```text
[Laptop: ROS 2 Jazzy] ──(CycloneDDS on lo)──> [Zenoh Peer]
                                                   │
                                          Wi-Fi (TCP :7447)
                                                   │
[Create 3 Base] <──(CycloneDDS on usb0)── [RPi: Zenoh Router]
```

For this lab, keep the robot's CycloneDDS interface restricted to `usb0`, ROS domain at `0`, and the discovery server disabled. Do not enable `ROS_SUPER_CLIENT` or remove the Zenoh service to troubleshoot missing topics. Preserve each robot's namespace in configuration, launch files and visualization settings. Check the USB connection, robot and bridge services, Wi-Fi endpoints and clocks before changing this architecture.

**Laptop side, since 2026-12-17: one `zenoh-bridge-ros2dds` process PER ROBOT**, not one shared process
for all of them. One shared process means restarting or redeploying ANY
single robot's bridge disrupts the whole process's internal routing table for a few seconds to minutes,
stalling odom/scan of the OTHER robots too (ping stays fine; it looks like those robots went silent for
no reason). Verified same day: redeploying robot3 stalled robot1 + robot5 odom for ~6 min until the
laptop bridge was restarted; after splitting into 4 processes, restarting robot3's bridge alone caused
zero interruption to robot1/robot2/robot5. `tb` runs `laptop/tb_all.sh`, which holds the list of robots
(namespace + IP), generates one config per robot, starts the bridges in parallel and stops them all
together on Ctrl+C.

## Customization Placeholders (Read Before Starting)

Throughout this guide, replace `<PLACEHOLDER>` values with your own setup parameters:

| Placeholder | Required? | Description & Example |
| :--- | :--- | :--- |
| `<WORKSPACE_DIR>` | Optional | Any folder on your Laptop to store this repo (e.g., `~/ros2_ws` or `~/projects`). |
| `<ROBOT_IP>` | **Required** | IPv4 address of the TurtleBot 4 on your Wi-Fi network (e.g., `192.168.1.101`). |
| `<ROBOT_NAMESPACE>` | Optional | Unique ROS 2 namespace per robot to avoid topic collisions (e.g., `/robot1`, `/tb4_a`). Required when running multiple robots. |
| `<WIFI_SSID>` | **Required** | Name of your lab/office Wi-Fi network (e.g., `"My_Lab_WiFi"`). |
| `<WIFI_PASSWORD>` | Optional | Wi-Fi password. Pass `""` if connecting to an open/passwordless network. |
| `<STATIC_IP/CIDR>` | Optional | Desired static IP + subnet mask for the robot (e.g., `192.168.1.101/24`). |
| `<GATEWAY>` | Optional | Default router gateway IP for your Wi-Fi network (e.g., `192.168.1.1`). |

## Repository Structure

```text
turtlebot4_zenoh_setup/
├── laptop/
│   ├── cyclonedds_laptop.xml   # Locks Laptop CycloneDDS to loopback (lo)
│   ├── tb_all.sh               # Robot list (namespace + IP); starts one Zenoh bridge per robot
│   └── env.sh                  # Laptop ROS/Zenoh environment variables & 'tb' alias
└── turtlebot4/
    ├── cyclonedds_rpi.xml      # Locks Robot CycloneDDS to Create 3 USB link (usb0)
    ├── zenoh_rpi.json5         # Robot Zenoh router config (listens on port 7447)
    ├── setup.bash              # Robot ROS 2 environment and namespace exports
    ├── zenoh-bridge.service    # Systemd service for auto-starting Zenoh on boot
    ├── setup_network.sh        # Helper script to configure Static Wi-Fi & port 7447
    ├── deploy_robot.sh         # Automated deployment script run from Laptop
    ├── pallet-localizer.service # Per-robot localizer (multi_robot pallet_localization) as a service
    └── deploy_localizer.sh     # Builds + (re)starts that service; --install the first time (sudo once)
```

---

## Phase 1: Laptop Setup (Ubuntu 24.04 + ROS 2 Jazzy)

Perform all steps below on your **Laptop**.

### 1. Install ROS 2 Dependencies

```bash
sudo apt update
sudo apt install -y \
  ros-jazzy-rmw-cyclonedds-cpp \
  ros-jazzy-teleop-twist-keyboard \
  ros-jazzy-rviz2 \
  git curl
```

### 2. Install `zenoh-bridge-ros2dds` (v1.9.0)

1. Download both `.deb` packages from the [Eclipse Zenoh ROS2DDS Releases](https://github.com/eclipse-zenoh/zenoh-plugin-ros2dds/releases) page into `~/Downloads`:
   - **Laptop (Intel/AMD):** `zenoh-bridge-ros2dds_1.9.0_amd64.deb`
   - **Robot (Raspberry Pi ARM64):** `zenoh-bridge-ros2dds_1.9.0_arm64.deb`

2. Install the `amd64` package on your Laptop and stage the `arm64` package in your home directory (`~/`) for automated robot deployment:

```bash
sudo dpkg -i ~/Downloads/zenoh-bridge-ros2dds_1.9.0_amd64.deb || sudo apt-get install -f -y
cp ~/Downloads/zenoh-bridge-ros2dds_1.9.0_arm64.deb ~/

# Verify installation
zenoh-bridge-ros2dds --version
```

The laptop and every robot must run the **same** bridge version. If the Eclipse apt
repository is configured, apt may install or upgrade the laptop to a newer release (on
2026-12-03 the laptop had 1.10.2 while the robots had 1.9.0); pin it:

```bash
sudo apt install --allow-downgrades -y zenoh-bridge-ros2dds=1.9.0
sudo apt-mark hold zenoh-bridge-ros2dds
```

### 3. Clone Repository & Configure Shell Environment

```bash
# Replace <WORKSPACE_DIR> with your preferred folder (Example: ~/ros2_ws)
mkdir -p <WORKSPACE_DIR>
cd <WORKSPACE_DIR>

git clone https://github.com/longnp54/turtlebot4_zenoh_setup.git
cd turtlebot4_zenoh_setup

chmod +x turtlebot4/deploy_robot.sh turtlebot4/setup_network.sh
```

Add ROS 2 and Laptop Zenoh environment variables to `~/.bashrc`:

```bash
cp ~/.bashrc ~/.bashrc.bak

grep -q "/opt/ros/jazzy/setup.bash" ~/.bashrc || echo "source /opt/ros/jazzy/setup.bash" >> ~/.bashrc
grep -q "turtlebot4_zenoh_setup/laptop/env.sh" ~/.bashrc || echo "source $PWD/laptop/env.sh" >> ~/.bashrc

source ~/.bashrc
```

Verify that `CYCLONEDDS_URI` points to `laptop/cyclonedds_laptop.xml`:

```bash
echo "$CYCLONEDDS_URI"
```

---

## Phase 2: TurtleBot 4 Network Setup (Wi-Fi, Static IP & Port 7447)

Perform these steps on **each TurtleBot 4 (Raspberry Pi)** so it is reachable on the same Wi-Fi network as your Laptop and allows Zenoh traffic on TCP port `7447`.

### 1. Access the Raspberry Pi Terminal

- **Option A (Direct):** Connect an HDMI monitor and USB keyboard to the Raspberry Pi.
- **Option B (AP Hotspot):** Connect your Laptop to the robot's default hotspot (`Turtlebot4`) and SSH in:
  ```bash
  ssh ubuntu@192.168.185.3
  ```
*(Default credentials — User: `ubuntu` | Password: `turtlebot4`)*

### 2. Connect Robot to Wi-Fi

Choose **either** a quick DHCP connection or a Static IP setup:

- **Option 2A — Quick DHCP Connection (Dynamic IP):**
  ```bash
  sudo nmcli dev wifi connect "<WIFI_SSID>" password "<WIFI_PASSWORD>"
  ip -4 -br addr show wlan0
  ```

- **Option 2B — Static IP + Firewall Setup (Recommended for Multi-Robot):**  
  Transfer `turtlebot4/setup_network.sh` to the robot (or use `/usr/local/sbin/tb4_setup_network.sh` after Phase 3) and run:
  ```bash
  chmod +x setup_network.sh

  # Syntax: ./setup_network.sh "<WIFI_SSID>" "<WIFI_PASSWORD>" "<STATIC_IP/CIDR>" "<GATEWAY>"
  # Example (Wi-Fi with password):
  ./setup_network.sh "My_Lab_WiFi" "secret123" "192.168.1.101/24" "192.168.1.1"

  # Example (Open Wi-Fi without password):
  ./setup_network.sh "My_Open_WiFi" "" "192.168.1.101/24" "192.168.1.1"
  ```

  A new or reset TurtleBot 4 already has a `50-wifis.yaml` written by `turtlebot4-setup` (usually a hotspot); the helper backs it up as `50-wifis.yaml.bak.<time>` and replaces it, so the hotspot turns off. The helper writes SSID and IP to `50-wifis.yaml` (mode 644, so `turtlebot4-setup` can read it and keeps these values; if it cannot, its Apply silently restores the hotspot) and gateway/DNS to `60-tb4-routes.yaml`, which `turtlebot4-setup` never touches. The helper stops if another Netplan file mentions `wlan0`, or if `50-wifis.yaml` was written by something else or also configures `eth0`/`usb0`. Inspect and reconcile those files manually, preserving any `usb0` configuration. Applying network changes can disconnect an SSH session; use local access when possible.

### 3. Verify Create 3 USB Connection

Confirm that the Raspberry Pi (`192.168.186.3`) can communicate with the Create 3 base (`192.168.186.2`) over `usb0`:

```bash
ping -c 3 192.168.186.2
```

---

## Phase 3: TurtleBot 4 Zenoh & CycloneDDS Setup

Install and configure `zenoh-bridge-ros2dds` (router mode on port `7447`) and CycloneDDS (`usb0` isolation) on **each TurtleBot 4**. Choose **Option A** (recommended) or **Option B**.

### Option A: Automated Deployment from Laptop (Recommended)

From your **Laptop terminal** (on the same Wi-Fi network as the robots), run `deploy_robot.sh` once per robot with its IP and unique namespace:

```bash
cd <WORKSPACE_DIR>/turtlebot4_zenoh_setup

# Syntax: ./turtlebot4/deploy_robot.sh <ROBOT_IP> <ROBOT_NAMESPACE>
# Example for multiple robots:
./turtlebot4/deploy_robot.sh 192.168.1.101 /robot1
./turtlebot4/deploy_robot.sh 192.168.1.102 /robot2
```

*(Enter the robot's SSH password when prompted — default is `turtlebot4`.)*

**What `deploy_robot.sh` automates on each robot:**
1. Copies and installs `~/zenoh-bridge-ros2dds_1.9.0_arm64.deb` on the Raspberry Pi.
2. Installs `/etc/turtlebot4/cyclonedds_rpi.xml` (pins CycloneDDS strictly to `usb0`).
3. Installs `/etc/turtlebot4/setup.bash` with your chosen `<ROBOT_NAMESPACE>`.
4. Installs `/etc/turtlebot4/zenoh_rpi.json5` (Zenoh router listening on `tcp/0.0.0.0:7447`).
5. Installs `/usr/local/sbin/tb4_setup_network.sh` for future network updates.
6. Installs the NetworkManager hook `/etc/NetworkManager/dispatcher.d/90-zenoh-usb0`: whenever `usb0` comes back up (every Create 3 reboot, red-ring recovery, factory reset or firmware update), it restarts `zenoh-bridge.service`. Without it the bridge rebuilds its routes without removing the old ones and the laptop receives every robot message 2–3 times. Each run logs `usb0 up: restarting zenoh-bridge` (`journalctl -t zenoh-usb0`).
7. Installs `zenoh-tf-check.service` (`/usr/local/sbin/tb4_zenoh_tf_check.sh`), started by
   `zenoh-bridge.service` after every (re)start: it checks that the bridge's DDS reader on
   `<ns>/tf` is VOLATILE and restarts the bridge (up to 5 times) if not. See *Robot model in
   RViz: "No transform" for wheels / wheel_drop* below. Log: `journalctl -t zenoh-tf-check`.
8. Restarts `turtlebot4.service`, then enables and restarts `zenoh-bridge.service` to apply the installed configuration.

The deploy also sets the timezone to `Asia/Ho_Chi_Minh`, backs up the Pi's chrony configuration and replaces active `server`/`pool` lines in that file with the lab NTP source `10.11.48.1`. Install chrony beforehand and verify that the gateway provides NTP. Included chrony configuration files can contain additional sources; inspect `chronyc sources -v` and `chronyc tracking` after deployment. The script installs a `/dev/rplidar` rule for USB ID `10c4:ea60`; verify the actual device ID and that the symlink resolves to the intended LiDAR. That rule grants access to all local users and may match other devices with the same USB ID.

The robot Zenoh configuration enables unicast compression and a 4 MiB receive buffer. Compression also depends on support and negotiation with the other endpoint. Verify the bridge starts with the installed Zenoh build and test scan performance on the actual network.

### Option B: Manual Setup Directly on TurtleBot 4 (Raspberry Pi)

If you prefer to configure the robot directly on the Raspberry Pi without `deploy_robot.sh`:

1. **Copy `zenoh-bridge-ros2dds_1.9.0_arm64.deb` and the `turtlebot4/` directory** onto the Raspberry Pi (e.g., into `~/turtlebot4/`).
2. **Install the Zenoh bridge package:**
   ```bash
   sudo dpkg -i ~/zenoh-bridge-ros2dds_1.9.0_arm64.deb || sudo apt-get install -f -y
   zenoh-bridge-ros2dds --version
   ```
3. **Install configuration files & set `<ROBOT_NAMESPACE>`** (replace `/robot1` with your desired namespace):
   ```bash
   sudo mkdir -p /etc/turtlebot4
   sudo cp ~/turtlebot4/cyclonedds_rpi.xml /etc/turtlebot4/cyclonedds_rpi.xml
   sudo cp ~/turtlebot4/zenoh_rpi.json5 /etc/turtlebot4/zenoh_rpi.json5
   sudo cp ~/turtlebot4/setup.bash /etc/turtlebot4/setup.bash

   # Replace <ROBOT_NAMESPACE> (Example: /robot1)
   sudo sed -i 's|ROBOT_NAMESPACE=.*|ROBOT_NAMESPACE="<ROBOT_NAMESPACE>"|g' /etc/turtlebot4/setup.bash
   ```
4. **Enable and start the Zenoh systemd service:**
   ```bash
   sudo cp ~/turtlebot4/zenoh-bridge.service /etc/systemd/system/zenoh-bridge.service
   sudo systemctl daemon-reload
   sudo systemctl enable zenoh-bridge.service
   sudo systemctl restart turtlebot4.service
   sudo systemctl restart zenoh-bridge.service
   ```

### 1. Verify Zenoh on Each Robot

Check that `zenoh-bridge.service` is active and listening on TCP port `7447`:

```bash
systemctl is-active zenoh-bridge.service
ss -tlnp | grep 7447
```

### 2. Register Robot IPs on the Laptop

On your **Laptop**, edit the `ROBOTS` list at the top of `laptop/tb_all.sh`, one `"<namespace> <IP>"` line per robot:

```bash
ROBOTS=(
  "robot1 <ROBOT_1_IP>"   # Example: "robot1 192.168.1.101"
  "robot2 <ROBOT_2_IP>"   # Example: "robot2 192.168.1.102"
)
```

Only edit the `ROBOTS` list; the bridge config is generated from it. Each robot's bridge routes
**only** its own `/<namespace>/...` interfaces. Every laptop interface that reaches a
robot becomes a DDS entity on its USB link that the Create 3 must discover: a `tb`
reconnect once pushed ~170 laptop service routes (AMCL, lifecycle, RViz parameter
clients) and the Create 3 froze with a red ring ~35 s later. The namespace in the list must
match the robot's, without the leading `/`. Scouting and gossip are off on both sides
so no bridge links to other Zenoh routers on the lab Wi-Fi.

---

## Phase 4: Daily Operation & Validation

### 1. Power On Robots
Turn on your robots and wait **45–60 seconds** until the Create 3 base chimes and its white LED ring turns solid.

### 2. Start the Zenoh Bridge on Laptop (Terminal 1)

```bash
tb                  # all robots in the ROBOTS list
tb robot1 robot3    # only these robots
```

On a shared lab network, name only the robots you are using: `tb` alone connects to every robot in the list,
including those other people are driving.

Keep this terminal running in the background while operating the robots.

### 3. Verify Topics & Control Robots (Terminal 2)

1. **List active robot topics:**
   ```bash
   ros2 daemon stop
   ros2 topic list
   ```
   Expected output includes topics prefixed with each active `<ROBOT_NAMESPACE>` (e.g., `/robot1/cmd_vel`, `/robot2/cmd_vel`).

2. **Check topic publish rate:**
   ```bash
   # Example: ros2 topic hz /robot1/wheel_status
   ros2 topic hz <ROBOT_NAMESPACE>/wheel_status
   ```

3. **Teleoperate a specific robot:**
   ```bash
   # Example: ros2 run teleop_twist_keyboard teleop_twist_keyboard --ros-args -r cmd_vel:=/robot1/cmd_vel
   ros2 run teleop_twist_keyboard teleop_twist_keyboard --ros-args -r cmd_vel:=<ROBOT_NAMESPACE>/cmd_vel -p stamped:=true -p frame_id:=base_link -p speed:=0.3 -p turn:=0.3
   ```

4. **Visualize a specific robot in RViz2 (with TF remapping):**
   ```bash
   # Example: rviz2 --ros-args -r /tf:=/robot1/tf -r /tf_static:=/robot1/tf_static
   rviz2 --ros-args -r /tf:=<ROBOT_NAMESPACE>/tf -r /tf_static:=<ROBOT_NAMESPACE>/tf_static
   ```

---

## Phase 5: Troubleshooting & Network Updates

### 1. `tb` is running, but no robot topics appear on Laptop
- Confirm the robot has finished booting (45–60s) and verify its current IP (`ip -4 -br addr show wlan0`).
- Ensure the IP in the `ROBOTS` list of `laptop/tb_all.sh` matches `<ROBOT_IP>`, then restart `tb`.
- SSH into the robot and verify services and port `7447`:
  ```bash
  systemctl is-active turtlebot4.service
  systemctl is-active zenoh-bridge.service
  ss -tlnp | grep 7447
  ```

### 2. `tb: command not found` or DDS cross-talk on Laptop
Reload `~/.bashrc` and verify environment variables:
```bash
source ~/.bashrc
echo "$RMW_IMPLEMENTATION"   # Expected: rmw_cyclonedds_cpp
echo "$CYCLONEDDS_URI"       # Expected: file:///.../laptop/cyclonedds_laptop.xml
alias tb
```

### Clock drift or missing `/odom` and `/scan`

Keep robot CycloneDDS on `usb0` and the Zenoh bridge active; do not add `wlan0` to the robot CycloneDDS configuration or enable a ROS discovery server to repair Wi-Fi connectivity. Preserve each robot's namespace. Check both the Pi and Create 3 clocks when investigating TF timestamp errors, and check laptop time as well.

In the lab, `10.11.48.1` is the intended NTP source; first confirm that it actually serves NTP and that chrony is installed. Inspect `chronyc sources -v` and `chronyc tracking` on the Pi, and verify the Create 3 time synchronization separately; restarting `turtlebot4.service` does not by itself prove synchronization. Changing timezone only affects displayed local time, not ROS timestamps. Do not blindly append NTP servers or disable existing sources without inspecting the robot's chrony configuration.

On the Pi, inspect each stream (replace `/robot5` with the robot's namespace):

```bash
ros2 topic echo /robot5/odom --field header.stamp --once
ros2 topic echo /robot5/scan --field header.stamp --once
```

These commands capture messages at different times, so their timestamps alone cannot establish a one-second synchronization bound. Compare each stamp with the time at which its message was received, or compare messages captured concurrently, and check TF availability. On the laptop, measure each rate separately: `ros2 topic hz /robot5/scan` and `ros2 topic hz /robot5/odom`.

### Robot messages arrive 2–3 times on the laptop (odom 40–60 Hz instead of 20 Hz)
Root cause (measured 2026-12-18 with `ros2 topic info -v` on the Pi): zenoh-bridge-ros2dds 1.9.0
keeps one DDS reader (route) for EVERY publisher it has ever seen on a topic and never removes the
ones whose publisher left. Each restart of a publishing process therefore adds one more copy on the
laptop (same stamp): robot1's `/robot1/pose` reached 6 readers after 6 localizer restarts, with one
publisher alive. Only a bridge restart clears them. What restarts it automatically now:
- `90-zenoh-usb0` hook: Create 3 reboot (below);
- drop-in `zenoh-bridge.service.d/partof-turtlebot4.conf` (`PartOf=turtlebot4.service`):
  `systemctl restart turtlebot4` restarts the bridge too;
- `pallet-localizer.service` restarts the bridge every time the localizer starts.
The drop-in and the localizer service are installed by `deploy_localizer.sh --install`.
A second cause seen the same day: localizers started by hand in the background (`setsid ... &`) ignore
SIGINT, so `pkill -INT` left the old one running next to the new one (two publishers). The service
(systemd stops the whole group with SIGTERM) and the new deploy_localizer.sh prevent it; check with
`pgrep -fa '[p]allet_localization/localizer '` (one line per robot).

Happens after a Create 3 reboot when the `90-zenoh-usb0` hook is missing. Compare the
rate on the Pi (should be normal) with the laptop, then restart only the bridge
(a few seconds, `turtlebot4.service` and the Create 3 keep running):
```bash
ssh -t ubuntu@<ROBOT_IP> 'sudo systemctl restart zenoh-bridge && systemctl is-active zenoh-bridge'
```
Install the hook on a robot deployed before it existed:
```bash
ssh -t ubuntu@<ROBOT_IP> 'sudo tee /etc/NetworkManager/dispatcher.d/90-zenoh-usb0 >/dev/null <<"HOOK"
#!/bin/sh
[ "$1" = "usb0" ] && [ "$2" = "up" ] || exit 0
systemctl is-active --quiet zenoh-bridge.service || exit 0
logger -t zenoh-usb0 "usb0 up: restarting zenoh-bridge"
systemctl restart zenoh-bridge.service
HOOK
sudo chmod 755 /etc/NetworkManager/dispatcher.d/90-zenoh-usb0'
```

### Create 3 light ring solid red, `/odom` stops, teleop does nothing
Solid red is a Create 3 error (pulsing red is low battery). The Pi side (lidar, Zenoh)
keeps running; only the Create 3 applications and its web server hang. Check, in order:
- Laptop bridge config is the repository `allow` list and the bridge versions match
  (see Phase 1). Do not restart `tb` repeatedly while robots run.
- Create 3 `ntp.conf` (web UI → Beta Features → Edit ntp.conf) contains only
  `server 192.168.186.3 prefer iburst minpoll 4 maxpoll 6  # Use RPi4 server`
  (the Pi serves time over `usb0`; a factory reset restores iRobot's defaults).
- The Create 3 is not joined to Wi-Fi (web UI → Connect); with Jazzy it must not be.
- Firmware is `I.0.0.FastDDS` (the "(Iron)" label is expected for Jazzy).

Open the Create 3 web UI through the Pi (keep the terminal open, browse `http://localhost:8080`):
```bash
ssh -L 8080:192.168.186.2:80 ubuntu@<ROBOT_IP>
```

### Lidar stopped (`/scan` 0 Hz)
On the dock, TurtleBot 4 power saving stops the lidar (`RPLIDAR stopped` in the
`turtlebot4.service` log). Undocking restarts it, or:
`ros2 service call <ROBOT_NAMESPACE>/start_motor std_srvs/srv/Empty`.
After unplugging / re-plugging the lidar USB cable the driver keeps the dead port and
publishes nothing, without an error (`journalctl -k` shows `cp210x ... disconnected`):
`ssh -t ubuntu@<ROBOT_IP> 'sudo systemctl restart turtlebot4'`.

### Robot model in RViz: "No transform" for wheels / wheel_drop
Only `base_link` of that robot reaches the laptop; `left_wheel`, `right_wheel`,
`wheel_drop_*` are missing. The robot bridge copies the QoS of its single `<ns>/tf` DDS
reader from the first `/tf` writer it discovers: `create3_repub` (TRANSIENT_LOCAL) or
`robot_state_publisher` (VOLATILE). A TRANSIENT_LOCAL reader cannot receive from the
VOLATILE writer (Pi log: `robot_state_publisher: New subscription discovered on topic
'<ns>/tf', requesting incompatible QoS`). The choice is made when the ROBOT bridge
starts (boot, `90-zenoh-usb0` hook, manual restart); restarting `tb` or RViz on the
laptop does not change it. zenoh-bridge-ros2dds 1.9.0 cannot force a route QoS, so the
deploy installs `zenoh-tf-check.service`, which restarts the bridge until the reader is
VOLATILE. Check / fix by hand:
```bash
ssh ubuntu@<ROBOT_IP> 'journalctl -t zenoh-tf-check --no-pager | tail -5'
ssh -t ubuntu@<ROBOT_IP> 'sudo systemctl restart zenoh-bridge'
```

### Turtlebot service restarts by itself in the middle of a run
`unattended-upgrades` installs updates (python, boost) and `needrestart` then restarts
`turtlebot4.service`. Disable automatic updates on every robot and update manually
between experiments:
```bash
ssh -t ubuntu@<ROBOT_IP> 'sudo systemctl disable --now unattended-upgrades apt-daily.timer apt-daily-upgrade.timer'
```

### 3. Switch Wi-Fi or Change Static IP Later
On the robot terminal, run the installed network helper script:

```bash
# Syntax: sudo /usr/local/sbin/tb4_setup_network.sh "<WIFI_SSID>" "<WIFI_PASSWORD>" "<STATIC_IP/CIDR>" "<GATEWAY>"
sudo /usr/local/sbin/tb4_setup_network.sh "<NEW_WIFI_SSID>" "<NEW_WIFI_PASSWORD>" "<NEW_STATIC_IP/CIDR>" "<NEW_GATEWAY>"
```

Then update the `ROBOTS` list in `laptop/tb_all.sh` with the new `<ROBOT_IP>` and restart `tb` on your Laptop.
