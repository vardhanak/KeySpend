# Contributing

Bug reports, fixes and new services are welcome. For a larger change, please
open an issue first.

The app is Swift and SwiftUI, in [`macos/`](macos). What it does is written down
rule by rule in [docs/SPEC.md](docs/SPEC.md).

## Build and test

Needs macOS 26 and the full Xcode.

```bash
cd macos && swift build && swift run keyspend-selftest
```

The self-test uses fake servers: it needs no keys and no network.

## Ground rules

1. **Never log, print or display a raw reply from a service.** Run it through
   `Sanitizer.clean` first. Gateway errors can contain other people's email
   addresses.
2. **API keys stay inside `Redacted`.** Call `.reveal()` only where a request
   header is built, or where the user asked to see or copy the key.
3. **Don't invent data.** If a service doesn't report a limit, a reset time or a
   currency, the app says so.
4. **No telemetry.** Network calls go only to services the user added, and the
   update feed.
5. **Refresh on events.** The only timer is the 15-minute alert check.
6. **No real data in tests or issues.** Replace keys, names, addresses, ids and
   amounts.

## Adding a service

1. The service needs a documented call that an ordinary API key may use to read
   a budget or balance.
2. Add a case to `AdapterKind` in `Provider.swift`. If the service has one
   address, put it in `fixedAddress`, so a key can't be sent anywhere else.
3. For a prepaid balance, add a small reader in `BalanceAdapters.swift`. For
   anything else, write a type that conforms to `UsageAdapter`.
4. Add made-up replies and checks to `macos/Sources/KeySpendTests/main.swift`.
5. Add the rules to `docs/SPEC.md`.
