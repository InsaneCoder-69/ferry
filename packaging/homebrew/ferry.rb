# Custom Homebrew tap formula template for Ferry ($0 forever, no paid Apple Developer notarization).
# Note: Homebrew 5.0's main cask repository disables un-notarized casks (Gatekeeper requirement).
# Host this file inside a custom tap repository (e.g. InsaneCoder-69/homebrew-ferry).
# Replace REPLACE_ON_RELEASE with the real SHA-256 of Ferry.zip from scripts/release.sh before publishing!
class Ferry < Formula
  desc "Open-source, end-to-end encrypted Android + Mac continuity ecosystem"
  homepage "https://github.com/InsaneCoder-69/ferry"
  version "2.2.0"
  url "https://github.com/InsaneCoder-69/ferry/releases/download/v#{version}/Ferry.zip"
  sha256 "REPLACE_ON_RELEASE"
  license "MIT"

  depends_on :macos => :ventura

  def install
    prefix.install "Ferry.app"
  end

  def caveats
    <<~EOS
      Ferry is ad-hoc signed ($0 forever, no paid Apple notarization).
      To link into /Applications:
        ln -sf "#{opt_prefix}/Ferry.app" /Applications/Ferry.app
      Or use the zero-quarantine one-line installer:
        curl -fsSL https://raw.githubusercontent.com/InsaneCoder-69/ferry/main/install.sh | bash
    EOS
  end

  test do
    assert_predicate prefix/"Ferry.app/Contents/MacOS/Ferry", :exist?
  end
end
