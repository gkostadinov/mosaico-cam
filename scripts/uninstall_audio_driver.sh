#!/bin/bash
# Removes the MosaicoCam Microphone audio driver from Core Audio.
#
# THIS SCRIPT ASKS FOR YOUR ADMINISTRATOR PASSWORD (sudo). It needs it to delete
# /Library/Audio/Plug-Ins/HAL/MosaicoCamMicrophone.driver and to restart Core Audio
# (coreaudiod). Restarting Core Audio stops all sound on this Mac for a moment; apps that were
# playing or recording may need to be restarted.
set -euo pipefail

INSTALLED=/Library/Audio/Plug-Ins/HAL/MosaicoCamMicrophone.driver

if [ ! -e "$INSTALLED" ]; then
  echo "The MosaicoCam Microphone driver is not installed ($INSTALLED does not exist)."
  exit 0
fi

echo "Removing needs administrator rights: sudo will now ask for your password."
echo "It deletes $INSTALLED and restarts Core Audio (sound stops for a moment)."
sudo -v
sudo rm -rf "$INSTALLED"
# launchd starts coreaudiod again right away, without the driver.
sudo killall coreaudiod || true
echo "Removed the MosaicoCam Microphone driver and restarted Core Audio."
