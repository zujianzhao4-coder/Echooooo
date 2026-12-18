cask "echooooo" do
  arch arm: "arm64"

  version "1.6.1"
  # Replace :no_check with the release SHA-256 from Echooooo-macOS-arm64.dmg.sha256
  # once the notarized DMG is published to GitHub Releases.
  sha256 :no_check

  url "https://github.com/zujianzhao4-coder/Echooooo/releases/download/v#{version}/Echooooo-macOS-#{arch}.dmg",
      verified: "github.com/zujianzhao4-coder/Echooooo/"
  name "Echooooo"
  desc "Local-first AI voice memory workbench for Mac, iPhone, Apple Watch, and open-source ESP32 hardware"
  homepage "https://github.com/zujianzhao4-coder/Echooooo"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"
  depends_on arch: :arm64

  app "Echooooo.app"

  zap trash: [
    "~/Library/Application Support/Echooooo",
    "~/Library/Caches/com.echobean.mac",
    "~/Library/Preferences/com.echobean.mac.plist",
    "~/Library/Saved Application State/com.echobean.mac.savedState",
  ]
end
