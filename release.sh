#!/bin/zsh
# Builds the download for people without Xcode: the standalone app plus the voice server,
# zipped as dist/InfiniteVoice.zip. With a version, also publishes it as a GitHub release:
#   ./release.sh            # build the zip only
#   ./release.sh v1.0       # build and publish
set -e
cd "${0:A:h}"
mkdir -p build/standalone
xcodegen -q --spec standalone.yml --project .
xcodebuild -project InfiniteVoiceStandalone.xcodeproj -scheme InfiniteVoice -configuration Release \
  -derivedDataPath build/standalone/dd -quiet build
app=build/standalone/dd/Build/Products/Release/InfiniteVoice.app
codesign --verify --deep "$app"

rm -rf dist && mkdir -p dist/InfiniteVoice/server/voices dist/InfiniteVoice/launch
d=dist/InfiniteVoice
ditto "$app" $d/InfiniteVoice.app
cp install.sh uninstall.sh README.md LICENSE $d/
cp launch/watch.sh $d/launch/
cp server/server.py server/requirements.txt $d/server/
cp server/voices/voices.json server/voices/aiden.wav server/voices/ryan.wav $d/server/voices/
ditto server/voices/short $d/server/voices/short
(cd dist && ditto -c -k --keepParent InfiniteVoice InfiniteVoice.zip)
echo "dist/InfiniteVoice.zip $(du -h dist/InfiniteVoice.zip | cut -f1)"

if [[ -n $1 ]]; then
  gh release create "$1" dist/InfiniteVoice.zip --title "InfiniteVoice $1" \
    --notes "Download InfiniteVoice.zip, unzip it, and follow \"Install (no Xcode)\" in the README."
fi
