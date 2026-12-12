cask "devtype" do
  version "1.2.0"
  sha256 :no_check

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
