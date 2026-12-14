#!/bin/zsh
# Sets up InfiniteVoice on this Mac: the voice server (Python + Qwen3-TTS), the menu bar app,
# and a small watcher that runs both only while Infinite Flight is open.
#
#   TEAM=ABCDE12345 ./install.sh     # your Apple Development team ID (see README)
set -e
cd "${0:A:h}"
root=$PWD
uid=$(id -u)

# 1. Signing: put your team ID where the app and its extension need it.
current=$(awk '/DEVELOPMENT_TEAM:/ {print $2}' project.yml)
TEAM=${TEAM:-$current}
if [[ $TEAM != $current ]]; then
  sed -i '' "s/$current/$TEAM/g" project.yml App/InfiniteVoice.entitlements Extension/InfiniteVoiceSynth.entitlements Shared/Voices.swift
  echo "Using team $TEAM"
fi

# 2. Tools.
command -v xcodebuild >/dev/null || { echo "Install Xcode first (App Store)."; exit 1; }
command -v xcodegen >/dev/null || { echo "Install XcodeGen first: brew install xcodegen"; exit 1; }
# 3. Voice server: Python environment and the Qwen3-TTS model (about 1 GB, downloaded once).
if [[ ! -x server/.venv/bin/python ]]; then
  if command -v uv >/dev/null; then uv venv -q --seed --python 3.12 server/.venv
  else
    py=""
    for p in python3.12 python3.13 python3.11; do command -v $p >/dev/null && { py=$p; break; }; done
    [[ -n $py ]] || { echo "Install Python 3.12 first: brew install python@3.12 (or brew install uv)"; exit 1; }
    $py -m venv server/.venv
  fi
fi
if command -v uv >/dev/null; then uv pip install -q --python server/.venv/bin/python -r server/requirements.txt
else server/.venv/bin/python -m pip install -q -r server/requirements.txt; fi
echo "Downloading the voice model (first time only)..."
server/.venv/bin/python -c "from huggingface_hub import snapshot_download; snapshot_download('mlx-community/Qwen3-TTS-12Hz-0.6B-Base-4bit')"

# 4. Startup files for this Mac.
mkdir -p launch ~/Library/LaunchAgents
cat > launch/com.kyleboas.infinitevoice.server.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.kyleboas.infinitevoice.server</string>
  <key>ProgramArguments</key><array><string>$root/server/.venv/bin/python</string><string>$root/server/server.py</string></array>
  <key>WorkingDirectory</key><string>$root/server</string>
  <key>EnvironmentVariables</key><dict><key>HF_HUB_OFFLINE</key><string>1</string></dict>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/tmp/infinitevoice.log</string>
  <key>StandardErrorPath</key><string>/tmp/infinitevoice.log</string>
</dict></plist>
PLIST
cat > launch/com.kyleboas.infinitevoice.app.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.kyleboas.infinitevoice.app</string>
  <key>ProgramArguments</key><array><string>$HOME/Applications/InfiniteVoice.app/Contents/MacOS/InfiniteVoice</string></array>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>/tmp/infinitevoice-app.log</string>
</dict></plist>
PLIST
watch=~/Library/LaunchAgents/com.kyleboas.infinitevoice.watch.plist
cat > $watch <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.kyleboas.infinitevoice.watch</string>
  <key>ProgramArguments</key><array><string>$root/launch/watch.sh</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>/tmp/infinitevoice-watch.log</string>
  <key>StandardErrorPath</key><string>/tmp/infinitevoice-watch.log</string>
</dict></plist>
PLIST

# 5. Build the app into ~/Applications, then start the watcher.
mkdir -p ~/Applications
./build.sh
launchctl bootout gui/$uid/com.kyleboas.infinitevoice.watch 2>/dev/null || true
launchctl bootstrap gui/$uid $watch
echo "Done. Open Infinite Flight: InfiniteVoice starts with it (menu bar), and stops when it quits."
