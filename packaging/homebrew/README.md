# Ferry Custom Homebrew Tap (Template)

Homebrew 5.0's official `homebrew/cask` repository rejects apps that are not notarized by Apple (`$99/yr`).
Because Ferry stays **$0 forever**, distribute it through:

1. **One-line installer (recommended, no quarantine flag):**
   ```bash
   curl -fsSL https://raw.githubusercontent.com/InsaneCoder-69/ferry/main/install.sh | bash
   ```
2. **Custom Homebrew tap (`InsaneCoder-69/homebrew-ferry`):**
   Copy `ferry.rb` into `Formula/ferry.rb` of the tap repository after replacing `REPLACE_ON_RELEASE` with the exact SHA-256 printed in `build/release/SHA256SUMS` by `scripts/release.sh`.
