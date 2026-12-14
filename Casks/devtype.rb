cask "devtype" do
  version "1.2.0"
  sha256 "37724065edd6139cca7bd1a714bb7fe26807478c25038bc85c25bba50bc2d337"

  url "https://github.com/bharathvbcr/DevType/releases/download/v#{version}/DevType-#{version}.dmg"
  name "DevType"
  desc "Native macOS menu bar app for reusable snippets, voice dictation, and secrets"
  homepage "https://github.com/bharathvbcr/DevType"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"

  app "DevType.app"

  zap trash: [
    "~/Library/Application Support/DevType",
    "~/Library/Preferences/com.devtype.app.plist",
  ]
end
