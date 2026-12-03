#!/bin/sh
#
# 2.16.4-pi4-gpio-fan.sh: restore temperature control of a Pi 4 case fan.
#
# The BiasiLinux Pi 4 image carried "dtoverlay=gpio-fan,gpiopin=14,temp=60000"
# in config.txt, so a fan with its control wire on GPIO 14 (the Raspberry Pi 4
# Case Fan and most third-party cases) only ran above 60 C. The Bookworm image
# that replaced it for the Pi 4 in 2.16.1 had no fan line, which leaves the
# control wire undriven and the fan running all the time.
#
# This adds the same line to the [pi4] section of the boot config, so it does
# nothing on a Pi 5 (whose fan header the kernel already controls). A config
# that already names a fan overlay, in any section, is left exactly as it is:
# someone chose that. It takes effect at the next reboot and never fails the
# update.

set -u

config="${PG_BOOT_CONFIG:-/boot/firmware/config.txt}"
fan_line='dtoverlay=gpio-fan,gpiopin=14,temp=60000'

[ -f "$config" ] || { echo "gpio-fan: no $config (not a Bookworm image); nothing to do"; exit 0; }

if grep -Ev '^[[:space:]]*(#|$)' "$config" | grep -Eq '^[[:space:]]*dtoverlay=(gpio-fan|pwm-gpio-fan|i2c-fan|rpi-poe|rpi-poe-plus)([,[:space:]]|$)'; then
 echo "gpio-fan: $config already configures a fan; left unchanged"
 exit 0
fi

tmp="$config.pgen-fan.$$"
if grep -Eq '^[[:space:]]*\[pi4\][[:space:]]*$' "$config"; then
 # First [pi4] section: put the line straight after its header.
 if ! awk -v line="$fan_line" '
   { print }
   !done && /^[[:space:]]*\[pi4\][[:space:]]*$/ { print line; done=1 }
  ' "$config" > "$tmp" 2>/dev/null; then
  rm -f "$tmp"
  echo "gpio-fan: could not prepare $config; left unchanged"
  exit 0
 fi
else
 if ! { cat "$config" && printf '\n# PGenerator+ Pi 4 case fan: on above 60 C\n[pi4]\n%s\n[all]\n' "$fan_line"; } > "$tmp" 2>/dev/null; then
  rm -f "$tmp"
  echo "gpio-fan: could not prepare $config; left unchanged"
  exit 0
 fi
fi

# Only replace the config with a result that kept every original line and
# gained exactly the one fan line.
if [ "$(grep -cxF "$fan_line" "$tmp" 2>/dev/null)" != "1" ] \
   || [ "$(grep -vxF "$fan_line" "$tmp" | grep -vE '^(# PGenerator\+ Pi 4 case fan: on above 60 C|\[pi4\]|\[all\]|)$' | cksum)" != "$(grep -vE '^(\[pi4\]|\[all\]|)$' "$config" | cksum)" ]; then
 rm -f "$tmp"
 echo "gpio-fan: the edited config did not verify; $config left unchanged"
 exit 0
fi

cp -p "$config" "$config.pgen-before-fan" 2>/dev/null
if mv -f "$tmp" "$config"; then
 sync
 echo "gpio-fan: added '$fan_line' to the [pi4] section of $config (active after a reboot)"
else
 rm -f "$tmp"
 echo "gpio-fan: could not write $config; left unchanged"
fi

exit 0
