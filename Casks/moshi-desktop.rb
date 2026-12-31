cask "moshi-desktop" do
  version :latest
  sha256 :no_check

  url "https://cdn.getmoshi.app/desktop-go/moshi-go-arm64.dmg"
  name "Moshi Desktop"
  desc "Client for managing AI coding sessions"
  homepage "https://getmoshi.app/desktop"

  depends_on arch: :arm64
  depends_on macos: :ventura

  app "Moshi.app"
end
