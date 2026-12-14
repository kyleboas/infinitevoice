#!/bin/zsh
# Build InfiniteVoice (app + speech extension), install to ~/Applications, register.
set -e
cd "${0:A:h}"
xcodegen -q
xcodebuild -project InfiniteVoice.xcodeproj -scheme InfiniteVoice -configuration Release -derivedDataPath build -quiet build
launchctl bootout gui/$(id -u)/com.kyleboas.infinitevoice.app 2>/dev/null || true
pkill -f "InfiniteVoice.app/Contents/MacOS/InfiniteVoice$" 2>/dev/null || true
pkill -f InfiniteVoiceSynth.appex 2>/dev/null || true
rm -rf ~/Applications/InfiniteVoice.app
mv build/Build/Products/Release/InfiniteVoice.app ~/Applications/
/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister -u "$PWD/build/Build/Products/Release/InfiniteVoice.app" 2>/dev/null || true
pluginkit -a ~/Applications/InfiniteVoice.app/Contents/PlugIns/InfiniteVoiceSynth.appex
# launch/watch.sh runs the app (through launchd, never twice) only while Infinite Flight is open.
if pgrep -xq infiniteflight; then launchctl bootstrap gui/$(id -u) launch/com.kyleboas.infinitevoice.app.plist; fi
echo installed
