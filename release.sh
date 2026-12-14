#!/bin/zsh
# Builds the download: one self-contained InfiniteVoice.app (menu bar app + its own Python and
# voice server), signed, notarized and packed as dist/InfiniteVoice.dmg, which the Homebrew
# cask (kyleboas/tap/infinitevoice) installs from the GitHub release.
#
#   ./release.sh            # build, sign and notarize the disk image
#   ./release.sh v1.1       # ... and publish it as a GitHub release
#
# Signing: SIGN = a "Developer ID Application" identity (found automatically), NOTARY = the
# notarytool keychain profile (default infinitevoice-notary). SIGN=- builds an unsigned
# (ad hoc) test copy and skips notarizing.
set -e
setopt null_glob
cd "${0:A:h}"
root=$PWD
NOTARY=${NOTARY:-infinitevoice-notary}
if [[ -z $SIGN ]]; then
  SIGN=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)
  [[ -n $SIGN ]] || { echo "No Developer ID Application certificate in the keychain (or run with SIGN=- for a test build)."; exit 1; }
fi
echo "signing as: $SIGN"

# 1. The app itself (BUNDLED build: no extension, runs the server, follows Infinite Flight).
xcodegen -q --spec standalone.yml --project .
xcodebuild -project InfiniteVoiceStandalone.xcodeproj -scheme InfiniteVoice -configuration Release \
  -derivedDataPath build/standalone/dd -quiet build
rm -rf build/release && mkdir -p build/release
app=build/release/InfiniteVoice.app
ditto build/standalone/dd/Build/Products/Release/InfiniteVoice.app $app
res=$app/Contents/Resources

# 2. Python 3.12 (python-build-standalone via uv), trimmed of what the server never uses.
uv python install -q 3.12.14
pyhome=$(dirname $(dirname $(uv python find 3.12.14)))
ditto $pyhome $res/python
py=$res/python/bin/python3.12
rm -rf $res/python/include $res/python/share $res/python/BUILD
rm -rf $res/python/lib/python3.12/{test,idlelib,tkinter,turtledemo,ensurepip,lib2to3}
rm -f $res/python/lib/python3.12/lib-dynload/_tkinter* $res/python/lib/libtcl* $res/python/lib/libtk*
rm -rf $res/python/lib/tcl* $res/python/lib/tk* $res/python/lib/itcl* $res/python/lib/thread*
find $res/python/bin -mindepth 1 ! -name python3.12 -delete

# 3. Exactly the packages in server/requirements.lock, each checked against its sha256.
UV_PYTHON_DOWNLOADS=never uv pip install -q --python $py --break-system-packages \
  --require-hashes --no-deps -r server/requirements.lock
site=$res/python/lib/python3.12/site-packages
rm -rf $site/pip $site/pip-*.dist-info
find $site -type d \( -name tests -o -name __pycache__ \) -prune -exec rm -rf {} +
find $res/python/bin -mindepth 1 ! -name python3.12 -delete   # package scripts point at this build folder

# 4. The voice server and voices (short clips only).
mkdir -p $res/server/voices
cp server/server.py $res/server/
cp server/voices/voices.json server/voices/aiden.wav server/voices/ryan.wav $res/server/voices/
ditto server/voices/short $res/server/voices/short
cp LICENSE $res/
mkdir -p $res/bin && cp packaging/infinitevoice $res/bin/   # the infinitevoice command
# Byte-code made now (the signed app is read-only); "unchecked-hash" keeps it valid after copying.
$py -I -m compileall -q -j0 --invalidation-mode unchecked-hash $res/python/lib/python3.12 $res/server >/dev/null

# 5. Sign every binary inside, then the app. Hardened runtime everywhere; only the bundled
# Python gets the two exceptions it needs (App/Python.entitlements).
ts=(--timestamp); [[ $SIGN == - ]] && ts=()
sign() { codesign --force --sign "$SIGN" --options runtime $ts "$@" }
find $res/python -type f \( -name '*.so' -o -name '*.dylib' -o -perm -u+x \) -print0 |
  while IFS= read -r -d '' f; do
    file -b "$f" | grep -q Mach-O || continue
    [[ $f == $py ]] && continue
    sign "$f" >/dev/null 2>&1 || { echo "failed to sign $f"; exit 1; }
  done
sign --entitlements App/Python.entitlements $py
sign --entitlements App/Bundled.entitlements $app
codesign --verify --deep --strict $app
echo "app: $(du -sh $app | cut -f1)"

# 6. Disk image: the app and an Applications shortcut to drag it onto.
rm -rf build/dmg dist && mkdir -p build/dmg dist
ditto $app build/dmg/InfiniteVoice.app
ln -s /Applications build/dmg/Applications
dmg=dist/InfiniteVoice.dmg
hdiutil create -quiet -volname InfiniteVoice -srcfolder build/dmg -fs HFS+ -format UDZO -ov $dmg
[[ $SIGN == - ]] || codesign --sign "$SIGN" --timestamp $dmg

# 7. Notarize with Apple and attach the ticket, so Gatekeeper opens it without warnings.
if [[ $SIGN != - ]]; then
  xcrun notarytool submit $dmg --keychain-profile "$NOTARY" --wait
  xcrun stapler staple $dmg
  spctl -a -t open --context context:primary-signature -v $dmg
fi
sum=$(shasum -a 256 $dmg | cut -d' ' -f1)
echo "$dmg $(du -h $dmg | cut -f1)  sha256 $sum"

if [[ -n $1 ]]; then
  [[ $SIGN != - ]] || { echo "Not publishing an unsigned build."; exit 1; }
  ver=$(defaults read "$PWD/$app/Contents/Info" CFBundleShortVersionString)
  [[ v$ver == $1 ]] || { echo "Tag $1 doesn't match the app's version $ver (MARKETING_VERSION in standalone.yml)."; exit 1; }
  gh release create "$1" $dmg --title "InfiniteVoice $1" --notes "Install or update with Homebrew: \`brew install --cask kyleboas/tap/infinitevoice\` (or \`infinitevoice update\`). Signed by Kyle Boas (Developer ID) and notarized by Apple.

SHA-256: \`$sum\`"

  # Homebrew: brew install --cask kyleboas/tap/infinitevoice
  tap=build/homebrew-tap; rm -rf $tap
  gh repo view kyleboas/homebrew-tap >/dev/null 2>&1 ||
    gh repo create kyleboas/homebrew-tap --public --description "Homebrew tap for InfiniteVoice"
  gh repo clone kyleboas/homebrew-tap $tap -- -q 2>/dev/null || { mkdir -p $tap && git -C $tap init -q -b main &&
    git -C $tap remote add origin https://github.com/kyleboas/homebrew-tap.git }
  mkdir -p $tap/Casks
  sed -e 1,2d -e "s/VERSION/$ver/" -e "s/SHA256/$sum/" packaging/infinitevoice.rb > $tap/Casks/infinitevoice.rb
  git -C $tap add Casks/infinitevoice.rb
  git -C $tap commit -qm "infinitevoice $ver"
  git -C $tap push -q origin HEAD:main
  echo "Homebrew tap updated: brew install --cask kyleboas/tap/infinitevoice"
fi
