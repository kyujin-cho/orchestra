# sing-box-for-apple

Experimental iOS/macOS/tvOS client for sing-box, the universal proxy platform.

## Documentation

[SFI](https://sing-box.sagernet.org/installation/clients/sfi/) | [SFM](https://sing-box.sagernet.org/installation/clients/sfm/)

## orchestra

This fork ships the iOS app as **orchestra**: it runs NetBird, Tailscale and WireGuard side by side from the single iOS VPN slot, using the sing-box fork [orchestra-core](https://github.com/kyujin-cho/orchestra-core). Design documents are in [docs/design](docs/design/README.md).

### Building Libbox.xcframework

The app links `Libbox.xcframework` from the repository root (gitignored, never committed). Build it from an orchestra-core checkout next to this repository (`../orchestra-core`):

```sh
cd ../orchestra-core
make lib_install            # SagerNet gomobile v0.1.13 into $(go env GOPATH)/bin
go run ./cmd/internal/build_libbox -target apple -platform ios,iossimulator,macos
```

`build_libbox` moves the result to `../sing-box-for-apple/Libbox.xcframework`, so this checkout must keep that directory name. Omit `-platform` to also build tvOS.

### Identifiers and signing

Project-level settings live in `Orchestra.xcconfig`:

- iOS app family (SFI and the extensions it embeds, that is every target built with the iOS or iOS Simulator SDK): bundle ID `dev.bluehouse.orchestra`, App Group `group.dev.bluehouse.orchestra`, display name "orchestra", URL schemes `orchestra` (NetBird login links, `orchestra://netbird/login?tag=<endpoint>`) and `sing-box`. The App Group doubles as the shared keychain access group of the app and its extensions.
- macOS and tvOS apps keep the upstream identifiers (`io.nekohasekai.sfamt`) for now: the macOS helper daemon and its launchd plist hard-code them.
- The NetBird endpoint keeps its `config_path` (the WireGuard key) in the App Group: a relative `config_path`, or the default `netbird/config.json`, resolves against the shared container.

To sign with your own team, create `Local.xcconfig` next to `Orchestra.xcconfig` (it is gitignored) instead of editing the project:

```
ORCHESTRA_DEVELOPMENT_TEAM = ABCDE12345
```

Other settings from `Orchestra.xcconfig` can be overridden there too; to change the iOS bundle ID, override the SDK-conditional form, `BASE_PACKAGE_IDENTIFIER[sdk=iphone*] = com.example.orchestra`. `SFI/Info.plist` also names the iCloud container `iCloud.dev.bluehouse.orchestra` literally, because Xcode does not expand build settings in plist keys; change it together with the bundle ID. A paid Apple Developer Program team is required for the Network Extension entitlement.

### NetBird sign-in

On iOS, Tools → NetBird → Sign In (also opened by `orchestra://netbird/login?tag=<endpoint>` and the "needs login" notification) registers or re-authenticates a netbird endpoint from the app while the service runs. Set `"jwt_from_platform": true` on the endpoint so it waits for this sign-in instead of needing a credential in the profile.

- **SSO**: the app asks the endpoint's management server for its identity provider's flow. PKCE opens the sign-in page in an `ASWebAuthenticationSession`, and the identity provider redirects to a loopback listener in the app. The device code flow shows a code to confirm on the verification page; use it when the identity provider does not allow the `http://localhost` redirect. The resulting JWT goes to the extension with `NetBirdSubmitJWT` and is never stored or logged.
- **Setup key**: typed into a secure field, handed to the extension with `NetBirdSubmitSetupKey`, then cleared. It is never stored, because the WireGuard key in `config_path` identifies the peer afterwards.
- **Session expiry**: the session deadline comes from management (`sessionExpiresAt`), so it follows the server's peer login expiration setting. The endpoint view counts down to it, and the app schedules a local notification an hour before the deadline (or after 90 % of the remaining time for shorter sessions) that opens the sign-in screen to renew the session. Notification permission is requested once, after the first SSO sign-in.

### Device diagnostics

Tools → Debug → Memory Diagnostics (iOS) records the Network Extension's `phys_footprint`, available memory, Go runtime stats and endpoint states every 10 s into the App Group (on by default in Debug builds; a toggle on that screen in Release builds), detects unclean extension exits, runs a handoff probe and exports one JSONL file. `scripts/analyze-memory.py` turns an export into the ADR 0001 gate verdict (`python3 -m unittest discover -s scripts -p 'test_*.py'` tests it). The procedure is in [docs/design/device-test-runbook.md](docs/design/device-test-runbook.md).

## License

```
Copyright (C) 2022 by nekohasekai <contact-sagernet@sekai.icu>

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program. If not, see <http://www.gnu.org/licenses/>.
```