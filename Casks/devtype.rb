cask "devtype" do
  version "1.5.0"
  sha256 "1be39fc08f3b2286b84d1d3420a451cb3795a120ce224148ef51fa9b5b1c0641"

  url "https://github.com/bharathvbcr/DevType/releases/download/v#{version}/DevType-#{version}.dmg"
  name "DevType"
  desc "Menu bar app for reusable snippets, voice dictation, and secrets"
  homepage "https://github.com/bharathvbcr/DevType"

  livecheck do
    url :url
    strategy :github_releases
  end

  depends_on macos: :sonoma

  app "DevType.app"

  zap trash: [
    "~/Library/Application Support/DevType",
    "~/Library/Preferences/com.devtype.app.plist",
  ]
end
