# Homebrew cask, published to github.com/kyleboas/homebrew-tap by release.sh
# (VERSION and SHA256 are filled in there).
cask "infinitevoice" do
  version "VERSION"
  sha256 "SHA256"

  url "https://github.com/kyleboas/infinitevoice/releases/download/v#{version}/InfiniteVoice.dmg"
  name "InfiniteVoice"
  desc "Natural AI voices for Infinite Flight's radio calls"
  homepage "https://github.com/kyleboas/infinitevoice"

  depends_on arch: :arm64
  depends_on macos: ">= :sonoma"

  app "InfiniteVoice.app"
  binary "#{appdir}/InfiniteVoice.app/Contents/Resources/bin/infinitevoice"

  uninstall quit: "com.kyleboas.infinitevoice"

  zap trash: [
    "~/Library/Application Support/InfiniteVoice",
    "~/Library/Logs/InfiniteVoice",
    "~/Library/Preferences/com.kyleboas.infinitevoice.plist",
  ]

  caveats <<~EOS
    Open InfiniteVoice once, and allow Screen Recording when macOS asks. It then runs by
    itself whenever Infinite Flight is open. Update with: infinitevoice update
  EOS
end
