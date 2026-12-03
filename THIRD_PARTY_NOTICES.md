# ClashForge third-party notices

The [MIT license](LICENSE) covers ClashForge's own code unless otherwise noted. It does not relicense bundled third-party software, data or artwork. This inventory records the mobile build inputs; it is not an exhaustive bill of materials or permission to submit a particular store build.

## Mihomo (MetaCubeX and upstream contributors)

Both pinned source trees contain the GNU General Public License, version 3. [Full license text bundled with the mobile app](mobile/assets/licenses/Mihomo-LICENSE.txt). Use the license and copyright notices from the **actual source version**, not a badge on the upstream default branch.

- **Android:** [Mihomo v1.19.29](https://github.com/MetaCubeX/mihomo/tree/v1.19.29) · [license](https://github.com/MetaCubeX/mihomo/blob/v1.19.29/LICENSE). The [Android release recipe](.github/workflows/android-release.yml) packages the core as `libmihomo.so`. For `arm64-v8a` it builds from source with `cmfa,with_gvisor`, runs the [CA preparation script](mobile/scripts/prepare-mihomo-ca.py), and patches the `sing-tun` file-descriptor check. For `x86_64` and `armeabi-v7a` it packages the upstream `android-amd64` and `android-armv7` release binaries respectively. The ARM64 source changes must not be attributed to those prebuilt binaries.
- **iOS:** [Mihomo v1.18.10](https://github.com/MetaCubeX/mihomo/tree/v1.18.10) · [license](https://github.com/MetaCubeX/mihomo/blob/v1.18.10/LICENSE). [MihomoBridge's module definition](mobile/ios/MihomoBridge/go.mod) and [lock information](mobile/ios/MihomoBridge/go.sum) identify its Go inputs, including local replacements in the bridge tree. [The build script](mobile/scripts/build-mihomo-ios.sh) uses `gomobile bind` to build `Mihomobridge.xcframework`; the [Packet Tunnel extension](mobile/ios/PacketTunnel/PacketTunnelProvider.swift) imports the bridge. This is bundled core code, not merely a remote API client.

## Other mobile inputs

- Flutter, Dart packages, platform plugins and native dependencies retain their own licenses. See [pubspec.lock](mobile/pubspec.lock) and the app's **About → Licenses** page. Flutter's generated notices do not replace an audit of native binaries, Go modules or data files.
- Both [Android](.github/workflows/android-release.yml) and [iOS](.github/workflows/ios-ci.yml) fetch `country.mmdb` and `geosite.dat` from [MetaCubeX/meta-rules-dat releases](https://github.com/MetaCubeX/meta-rules-dat/releases). The recipes currently use a moving `latest` URL. Record the exact assets and hashes at build time and verify each underlying dataset's redistribution and attribution terms. Do not label the data MIT or assume the aggregator's license covers every source.

## Before publishing a store artifact

1. Inspect the **actual** Play AAB (each shipped ABI) and signed iOS archive (including `PlugIns/*.appex`). Record the build ID, ClashForge commit, component versions, file digests, modifications and applicable notices separately for each artifact. Current release recipes produce split Android APKs and an unsigned iOS build; neither proves the contents of a future store submission.
2. Retain and make available the complete corresponding source for covered binaries as required, including exact upstream revisions, local changes, build/install scripts and dependency inputs; verify the source delivery route as an unauthenticated recipient. A generic upstream link, this inventory, or an in-app license page alone is **not** fulfillment. Include required notices for the actual distribution.
3. **iOS release gate:** before shipping a build containing Mihomo through the App Store, document a rights review that covers the combined extension, its dependencies and the store's distribution terms. If additional permission is needed, obtain it from the relevant rightsholders, replace the component, or omit the core and tunnel extension from a management-only build. ClashForge does not grant an exception on behalf of upstream. No separate App Store permission is asserted here.
