#!/bin/sh

set -eu

# The 2026 LG meter profiles have the year in their names from this release, and
# the LG G6 profile measured with an i1 Pro 2 is no longer included. An update
# leaves the old files in place, so remove them. Saved settings that name one are
# moved to the current profile by the web server.
dir="${PG_MIGRATION_ROOT:-}/usr/share/PGenerator/ccss"
while IFS= read -r name; do
 [ -n "$name" ] || continue
 rm -f -- "$dir/$name"
done <<'EOF'
LG_C6_(WRGB_OLED)_-_X-Rite_ColorChecker_Studio_10nm.ccss
LG_G6_(WRGB_OLED)_-_X-Rite_i1_Pro_2_3nm.ccss
LG_B6_(WRGB_OLED)_-_JETI_1501_45nm.ccss
LG_55G6_(WRGB_OLED)_-_Colorimetry_Research_CR-250_4nm.ccss
LG_65G6_(WRGB_OLED)_-_Colorimetry_Research_CR-300_2nm.ccss
LG_77G6_(WRGB_OLED)_-_Colorimetry_Research_CR-300_2nm.ccss
LG_83G6_(WRGB_OLED)_-_Colorimetry_Research_CR-300_2nm.ccss
LG_77C6H_(Primary_RGB_Tandem_WRGB_OLED_20)_-_Colorimetry_Research_CR-300_2nm.ccss
EOF

printf 'Removed renamed LG meter profiles for %s -> %s\n' \
 "${PG_UPDATE_FROM:-unknown}" "${PG_UPDATE_TO:-unknown}"
