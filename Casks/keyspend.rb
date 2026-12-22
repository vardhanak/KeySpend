cask "keyspend" do
  version "0.1.1"
  sha256 "480af9ee8d2723165665516b609cae315f3a12283c9e1edda899ed9a91644a57"

  url "https://github.com/vardhanak/KeySpend/releases/download/v#{version}/KeySpend-#{version}.zip"
  name "KeySpend"
  desc "Menu bar view of what is left on AI subscriptions and API keys"
  homepage "https://github.com/vardhanak/KeySpend"

  depends_on macos: :tahoe

  app "KeySpend.app"

  zap trash: [
    "~/Library/Application Support/KeySpend",
    "~/Library/Preferences/io.github.vardhanak.KeySpend.plist",
  ]

  caveats <<~EOS
    This build isn't notarized by Apple, so macOS blocks it the first time.
    To allow it, open the app once, then choose Open Anyway in
    System Settings > Privacy & Security.

    API keys are kept in your login Keychain. Uninstalling does not remove
    them; delete them in Keychain Access (search "KeySpend").
  EOS
end
