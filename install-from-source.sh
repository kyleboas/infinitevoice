#!/bin/zsh
# Sets up InfiniteVoice on this Mac: the voice server (Python + Qwen3-TTS), the menu bar app,
# and a small watcher that runs both only while Infinite Flight is open.
#
#   (the ready-made app installs with: curl -fsSL https://raw.githubusercontent.com/kyleboas/infinitevoice/main/install.sh | sh)
#   TEAM=ABCDE12345 ./install-from-source.sh   # from source: your Apple Development team ID (see README)
set -e
cd "${0:A:h}"
root=$PWD
uid=$(id -u)
# The download comes with the app already built; the source needs Xcode to build it.
prebuilt=0; [[ -d InfiniteVoice.app ]] && prebuilt=1
# Files from a download are flagged by macOS; clear the flag so the app and scripts can run.
[[ $prebuilt == 1 ]] && xattr -dr com.apple.quarantine "$root" 2>/dev/null || true

[[ $(uname -m) == arm64 ]] || { echo "InfiniteVoice needs a Mac with Apple silicon (M1 or later)."; exit 1; }

if [[ $prebuilt == 0 ]]; then
  # 1. Signing: put your team ID where the app and its extension need it.
  current=$(awk '/DEVELOPMENT_TEAM:/ {print $2}' project.yml)
  TEAM=${TEAM:-$current}
  if [[ $TEAM != $current ]]; then
    sed -i '' "s/$current/$TEAM/g" project.yml App/InfiniteVoice.entitlements Extension/InfiniteVoiceSynth.entitlements Shared/Voices.swift
    echo "Using team $TEAM"
  fi
  # 2. Tools for building.
  command -v xcodebuild >/dev/null || { echo "Install Xcode first (App Store), or use the ready-made download."; exit 1; }
  command -v xcodegen >/dev/null || { echo "Install XcodeGen first: brew install xcodegen"; exit 1; }
fi

# uv sets up Python for the voice server (it downloads its own Python; nothing else needed).
export PATH="$HOME/.local/bin:$PATH"
if ! command -v uv >/dev/null; then
  echo "Installing uv (Python manager, from astral.sh)..."
  curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh >/dev/null
fi
# 3. Voice server: Python environment and the Qwen3-TTS model (about 1 GB, downloaded once).
if [[ ! -x server/.venv/bin/python ]]; then
  uv venv -q --seed --python 3.12 server/.venv
fi
uv pip install -q --python server/.venv/bin/python -r server/requirements.txt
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
  <key>ProcessType</key><string>Interactive</string>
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
if [[ $prebuilt == 1 ]]; then
  launchctl bootout gui/$uid/com.kyleboas.infinitevoice.app 2>/dev/null || true
  pkill -f "InfiniteVoice.app/Contents/MacOS/InfiniteVoice$" 2>/dev/null || true
  rm -rf ~/Applications/InfiniteVoice.app
  ditto InfiniteVoice.app ~/Applications/InfiniteVoice.app
  if pgrep -xq infiniteflight; then launchctl bootstrap gui/$uid launch/com.kyleboas.infinitevoice.app.plist; fi
else
  ./build.sh
fi
launchctl bootout gui/$uid/com.kyleboas.infinitevoice.watch 2>/dev/null || true
launchctl bootstrap gui/$uid $watch
echo "Done. Open Infinite Flight: InfiniteVoice starts with it (menu bar), and stops when it quits."
