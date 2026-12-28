cask "sibdocks" do
  version "0.1.1"
  sha256 "564fc12ec00bc2a3ed6dd0f00409868e8d9a11a2d0d8974b7acd84bad2acd037"

  url "https://github.com/Artlands/sibdocks/releases/download/v#{version}/SibDocks-#{version}.zip"
  name "SibDocks"
  desc "Per-display window dock for macOS"
  homepage "https://github.com/Artlands/sibdocks"

  livecheck do
    url "https://github.com/Artlands/sibdocks"
    strategy :github_latest
  end

  depends_on macos: :tahoe

  app "SibDocks.app"

  caveats do
    <<~EOS
      SibDocks needs Accessibility access to enumerate and control windows.
      Enable it in System Settings → Privacy & Security → Accessibility.
    EOS
  end

  zap trash: [
    "~/Library/Preferences/com.artlands.sibdocks.plist",
    "~/Library/Saved Application State/com.artlands.sibdocks.savedState",
  ]
end
