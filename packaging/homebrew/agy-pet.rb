cask "agy-pet" do
  version "0.2.1"
  # Automatically stamped with the real DMG SHA-256 from SHA256SUMS.txt by
  # scripts/stamp-homebrew-cask.sh during .github/workflows/release.yml.
  # Never ship :no_check or a fabricated digest; run the stamping script before publishing.
  sha256 "REPLACE_WITH_RELEASE_DMG_SHA256"

  url "https://github.com/pengzuhao/agy-pet/releases/download/v#{version}/AgyPet-v#{version}-macos.dmg"
  name "AGY-Pet"
  desc "100% local desktop companion for AI coding agents on macOS"
  homepage "https://github.com/pengzuhao/agy-pet"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :ventura"

  app "AgyPet.app"

  postflight do
    system_command "/usr/bin/xattr",
                   args: ["-dr", "com.apple.quarantine", "#{appdir}/AgyPet.app"],
                   sudo: false
  end

  zap trash: [
    "~/.config/agy-pet",
    "~/Library/Application Support/AgyPet",
    "~/Library/Preferences/com.agypet.app.plist",
  ]
end
