cask "keyspend" do
  version "0.1.0"
  sha256 "d657ed133d9bc3ab17775fe34e8fc5d721a6d12272563d825a375497a4fa426c"

  url "https://github.com/vardhanak/KeySpend/releases/download/v#{version}/KeySpend-#{version}.zip"
  name "KeySpend"
  desc "Menu bar view of how much AI budget is left"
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
