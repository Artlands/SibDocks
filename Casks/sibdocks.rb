cask "sibdocks" do
  version "0.1.2"
  sha256 "8afa56ed8600ef2e18b380a00906ec6e5a835480d7d5790a4f396d73a122e7c9"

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
