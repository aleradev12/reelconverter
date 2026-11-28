# Source of the cask published in aleradev12/homebrew-tap.
# The current app is ad-hoc signed, not notarized; see the README before installing.
cask "reelconverter" do
  version "1.2"
  sha256 "1a1974ae4e8a9d00c36781435449121391a9644f7dafbade2297236ebdfbd081"

  url "https://github.com/aleradev12/reelconverter/releases/download/v#{version}/ReelConverter-v#{version}-macos-arm64.zip"
  name "ReelConverter"
  desc "Native batch video converter using FFmpeg"
  homepage "https://github.com/aleradev12/reelconverter"

  depends_on macos: :ventura
  depends_on arch: :arm64
  app "ReelConverter.app"
end
