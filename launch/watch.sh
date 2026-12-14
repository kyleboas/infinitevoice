#!/bin/zsh
# Runs InfiniteVoice only while Infinite Flight is open: starts the voice server and the
# menu bar app when the game opens, and stops both (freeing the voice model's memory) when it quits.
here="${0:A:h}"
domain="gui/$(id -u)"
agents=(server app)
up() { for a in $agents; do launchctl print "$domain/com.kyleboas.infinitevoice.$a" >/dev/null 2>&1 || launchctl bootstrap "$domain" "$here/com.kyleboas.infinitevoice.$a.plist"; done; }
down() { for a in ${(Oa)agents}; do launchctl bootout "$domain/com.kyleboas.infinitevoice.$a" 2>/dev/null; done; }
state=""
while true; do
  if pgrep -xq infiniteflight; then now=on; else now=off; fi
  if [[ $now != $state ]]; then
    echo "$(date '+%F %T') Infinite Flight $now"
    if [[ $now == on ]]; then up; else down; fi
    state=$now
  fi
  sleep 2
done
