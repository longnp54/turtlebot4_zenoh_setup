#!/usr/bin/env bash

# Resolve the absolute project directory from the location of env.sh
if [ -n "${BASH_SOURCE[0]:-}" ]; then
  _SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
elif [ -n "${ZSH_VERSION:-}" ]; then
  _SCRIPT_DIR="$(cd "$(dirname "${(%):-%x}")" && pwd)"
else
  _SCRIPT_DIR="$(pwd)"
fi

export TB4_ZENOH_PROJECT_DIR="$(cd "$_SCRIPT_DIR/.." && pwd)"
unset _SCRIPT_DIR

# ROS 2 & CycloneDDS settings
export ROS_DOMAIN_ID=0
export RMW_IMPLEMENTATION=rmw_cyclonedds_cpp
export CYCLONEDDS_URI="file://$TB4_ZENOH_PROJECT_DIR/laptop/cyclonedds_laptop.xml"
unset ROS_AUTOMATIC_DISCOVERY_RANGE

# Shortcut that starts the laptop Zenoh bridges: one process per robot (isolated, see tb_all.sh)
alias tb="bash \"$TB4_ZENOH_PROJECT_DIR/laptop/tb_all.sh\""