cask "agy-pet" do
  version "0.2.0"
  sha256 :no_check # Update with the release SHA256 from SHA256SUMS.txt when publishing to a tap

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
