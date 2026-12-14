#!/bin/zsh
# Removes InfiniteVoice from this Mac (the downloaded model stays in ~/.cache/huggingface).
uid=$(id -u)
for a in watch app server; do launchctl bootout gui/$uid/com.kyleboas.infinitevoice.$a 2>/dev/null; done
rm -f ~/Library/LaunchAgents/com.kyleboas.infinitevoice.watch.plist
rm -rf ~/Applications/InfiniteVoice.app
echo "InfiniteVoice removed."
