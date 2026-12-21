#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Network setup for TurtleBot 4 (static Wi-Fi + Create 3 USB + Zenoh port)
# ==============================================================================

SSID="${1:-}"
PASS="${2:-}"
WLAN_IP="${3:-}"
WLAN_GW="${4:-}"

info() { echo -e "\033[1;34m[INFO]\033[0m $1"; }
ok()   { echo -e "\033[1;32m[OK]\033[0m   $1"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $1"; }

# 1. Check the input arguments
if [[ -z "$SSID" || -z "$WLAN_IP" || -z "$WLAN_GW" ]]; then
  echo "❌ Missing network settings!"
  echo ""
  echo "Usage:"
  echo "  ./setup_network.sh <WIFI_NAME> <PASSWORD> <ROBOT_STATIC_IP/SUBNET> <GATEWAY>"
  echo ""
  echo "Example, Wi-Fi with a password:"
  echo "  ./setup_network.sh \"Lab_WiFi\" \"12345678\" \"192.168.1.101/24\" \"192.168.1.1\""
  echo ""
  echo "Example, open Wi-Fi without a password:"
  echo "  ./setup_network.sh \"Free_WiFi\" \"\" \"10.11.57.175/20\" \"10.11.48.1\""
  exit 1
fi

# 2. Never move other configurations automatically: one file may hold both wlan0 and usb0.
for f in /etc/netplan/*.yaml; do
  if [[ -f "$f" && "$f" != "/etc/netplan/50-wifis.yaml" && "$f" != "/etc/netplan/60-tb4-routes.yaml" ]] && sudo grep -q "wlan0" "$f"; then
    warn "File $f also mentions wlan0. Resolve the duplicate configuration and run again; do not delete the usb0 configuration."
    exit 1
  fi
done

# Do not put special characters into the YAML or overwrite a file with other settings.
if [[ "$SSID" == *'"'* || "$SSID" == *'\'* || "$SSID" == *$'\n'* || "$PASS" == *'"'* || "$PASS" == *'\'* || "$PASS" == *$'\n'* ]]; then
  warn "The SSID or password contains an unsupported character (double quote, backslash or newline)."
  exit 1
fi
# A new or reset robot already has a 50-wifis.yaml written by turtlebot4-setup (usually a hotspot).
# That file is backed up and replaced if it only configures Wi-Fi. Files written by anyone else are kept.
if [[ -e /etc/netplan/50-wifis.yaml ]] && ! sudo grep -q 'tb4_setup_network managed' /etc/netplan/50-wifis.yaml; then
  if sudo grep -q 'created by the turtlebot4-setup tool' /etc/netplan/50-wifis.yaml \
     && ! sudo grep -qE '^[[:space:]]*(ethernets|eth0|usb0):' /etc/netplan/50-wifis.yaml; then
    # netplan ignores the .bak suffix, so the backup is never loaded.
    BACKUP="/etc/netplan/50-wifis.yaml.bak.$(date +%Y%m%d%H%M%S)"
    sudo cp -a /etc/netplan/50-wifis.yaml "$BACKUP"
    info "Backed up the turtlebot4-setup Wi-Fi configuration to $BACKUP"
  else
    warn "/etc/netplan/50-wifis.yaml exists and is not managed by this script; check it manually first."
    exit 1
  fi
fi

# 3. Write the netplan configuration for wlan0, split so that turtlebot4-setup stays in agreement:
#    50-wifis.yaml      what turtlebot4-setup reads and rewrites (SSID, password, IP, DHCP). It runs
#                       as ubuntu: if it cannot read this file it silently applies its hotspot default.
#    60-tb4-routes.yaml gateway and DNS, which turtlebot4-setup would drop; it never touches this file.
info "Configuring Wi-Fi ($SSID) with static IP ($WLAN_IP), gateway ($WLAN_GW)..."

if [[ -n "$PASS" ]]; then
  WIFI_AUTH="\"$SSID\":
          password: \"$PASS\""
else
  WIFI_AUTH="\"$SSID\": {}"
fi

sudo tee /etc/netplan/50-wifis.yaml > /dev/null <<EOF
# tb4_setup_network managed
network:
  version: 2
  wifis:
    renderer: NetworkManager
    wlan0:
      dhcp4: false
      optional: true
      addresses:
        - $WLAN_IP
      access-points:
        $WIFI_AUTH
EOF

sudo tee /etc/netplan/60-tb4-routes.yaml > /dev/null <<EOF
# tb4_setup_network managed
network:
  version: 2
  wifis:
    wlan0:
      routes:
        - to: default
          via: $WLAN_GW
      nameservers:
        addresses: [8.8.8.8, 1.1.1.1]
EOF

# 4. Apply. 50-wifis.yaml must be readable by ubuntu (turtlebot4-setup writes it that way too,
#    so a Wi-Fi password is visible to local users of the robot).
info "Applying the netplan configuration..."
sudo chown root:root /etc/netplan/50-wifis.yaml /etc/netplan/60-tb4-routes.yaml
sudo chmod 644 /etc/netplan/50-wifis.yaml
sudo chmod 600 /etc/netplan/60-tb4-routes.yaml
sudo netplan apply
sleep 2

# 5. Check the default route and Internet access
if ip route show default | grep -q "via $WLAN_GW"; then
  ok "Default gateway ($WLAN_GW) is set"
  if ping -c 2 -W 2 8.8.8.8 >/dev/null 2>&1; then
    ok "Internet (8.8.8.8) is reachable"
  else
    warn "Gateway is set but 8.8.8.8 does not answer (the Wi-Fi may block Internet for static IPs; LAN/Zenoh still works)"
  fi
else
  warn "No default route! Check that $WLAN_IP with its subnet mask is in the same network as gateway $WLAN_GW."
fi

# 6. Check the connection to the Create 3 base over usb0
info "Checking the USB connection to the Create 3..."
if ip -4 -br addr show usb0 2>/dev/null | grep -q "192.168.186.3"; then
  ok "usb0 has IP 192.168.186.3"
else
  warn "usb0 does not have IP 192.168.186.3 (check the USB cable to the Create 3)"
fi

if ping -I usb0 -c 2 -W 2 192.168.186.2 >/dev/null 2>&1; then
  ok "Create 3 (192.168.186.2) answers ping"
else
  warn "Cannot ping the Create 3 (192.168.186.2)"
fi

# 7. Open the Zenoh port (7447/tcp) if the UFW firewall is active & fix the locale
if command -v ufw >/dev/null 2>&1 && sudo ufw status | grep -q '^Status: active'; then
  info "Opening port 7447/tcp in UFW for Zenoh..."
  sudo ufw allow 7447/tcp >/dev/null
  ok "Port 7447/tcp is open"
fi

sudo sed -i 's/^# *en_US.UTF-8/en_US.UTF-8/' /etc/locale.gen 2>/dev/null || true
sudo locale-gen en_US.UTF-8 >/dev/null 2>&1 || true

# 8. Show the final result
echo "------------------------------------------------------------"
ok "Network setup complete! Current IP and route:"
ip -4 -br addr show wlan0 || true
ip route show default || true
echo "------------------------------------------------------------"
