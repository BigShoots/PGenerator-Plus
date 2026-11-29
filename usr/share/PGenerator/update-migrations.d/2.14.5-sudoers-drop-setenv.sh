#!/bin/sh
#
# 2.14.5-sudoers-drop-setenv.sh: the root helper rule used to carry
# SETENV, which let the unprivileged daemon user run the helper with an
# environment of its choosing (PERL5OPT, LD_PRELOAD, ...) and so become
# root. From this release the daemon pipes requests to the helper on stdin
# and never needs "sudo -E".
#
# The overlay already ships the corrected etc/sudo/sudoers.d/PGenerator.
# This migration fixes any other copy of the rule (an image may also carry
# /etc/sudoers.d/PGenerator). It edits a file only when visudo is present
# and accepts the result, so a failure leaves the file exactly as it was;
# the new daemon code works with either rule. It never fails the update.

set -u

rule_old='pgenerator ALL = (root) NOPASSWD:SETENV: PGENERATOR_CMD'
rule_new='pgenerator ALL = (root) NOPASSWD: PGENERATOR_CMD'

visudo_bin=""
for v in /usr/sbin/visudo /sbin/visudo /usr/bin/visudo; do
 [ -x "$v" ] && { visudo_bin=$v; break; }
done

for f in /etc/sudo/sudoers.d/PGenerator /etc/sudoers.d/PGenerator; do
 [ -f "$f" ] || continue
 grep -qxF "$rule_old" "$f" 2>/dev/null || continue
 if [ -z "$visudo_bin" ]; then
  echo "sudoers: $f still grants SETENV (no visudo to validate an edit); left unchanged"
  continue
 fi
 tmp="$f.pgen-migrate.$$"
 if ! awk -v o="$rule_old" -v n="$rule_new" '$0==o{print n; next} {print}' "$f" > "$tmp" 2>/dev/null; then
  rm -f "$tmp"
  echo "sudoers: could not prepare $f; left unchanged"
  continue
 fi
 chown root:root "$tmp" 2>/dev/null
 chmod 0440 "$tmp" 2>/dev/null
 if "$visudo_bin" -c -q -f "$tmp" >/dev/null 2>&1 && mv -f "$tmp" "$f"; then
  echo "sudoers: removed SETENV from the root helper rule in $f"
 else
  rm -f "$tmp"
  echo "sudoers: validation failed for $f; left unchanged"
 fi
done

exit 0
