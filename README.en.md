# Tivora

[简体中文](README.md)

Tivora is a VPN client for HarmonyOS. The UI is written in ArkTS and the proxy core is built on the open-source [clash-rs](https://github.com/Watfaq/clash-rs) project. The app ships without any nodes; users import them through a subscription link or a local config file.

## Screenshots

| Disconnected | Connected | Node selection |
| --- | --- | --- |
| <img src="docs/screenshots/home-disconnected.jpg" alt="Disconnected" width="200"> | <img src="docs/screenshots/home-connected.jpg" alt="Connected" width="200"> | <img src="docs/screenshots/nodes.jpg" alt="Node selection" width="200"> |

| Import nodes | Settings |
| --- | --- |
| <img src="docs/screenshots/import.jpg" alt="Import nodes" width="200"> | <img src="docs/screenshots/settings.jpg" alt="Settings" width="200"> |

Node names in the screenshots are covered.

## Features

- **One-tap connect**: creates a TUN interface through the system VPN API. The core takes over all traffic and routes it by rules.
- **Subscription import**: paste a Clash subscription link to import its nodes. Importing the same link again updates it.
- **Local config import**: imports `.yaml` / `.yml` files through the system file picker.
- **Multiple sources**: each imported source is stored separately and their nodes are merged. Sources can be reviewed and removed under "Manage sources".
- **Automatic subscription update**: while the app is open, subscriptions older than the chosen interval (6 / 12 / 24 hours) are downloaded again automatically. If a download fails or contains no nodes, the existing nodes are kept.
- **Node selection**: nodes are labeled by region, with search, favorites and latency testing.
- **Auto reconnect**: retries when the network recovers; stays off after a manual disconnect.

Network requests made by the app itself (for example downloading a subscription) bypass the VPN and always connect directly.

## Requirements

- DevEco Studio with the HarmonyOS SDK (`compatibleSdkVersion` is 5.0.5(17))
- Rust toolchain with the `aarch64-unknown-linux-ohos` target
- CMake and Ninja

## Building

1. Build the Rust core. The result is copied to `entry/libs/arm64-v8a/`:

   ```sh
   export DEVECO_SDK_HOME=<DevEco Studio install dir>/sdk
   ./scripts/build-native.sh
   ```

2. Open the project in DevEco Studio, set up your own signing certificate in `build-profile.json5` (signing details are not included in the repository), then build the HAP and install it on a device.

The system asks for VPN consent the first time you connect.

## Project layout

```
entry/src/main/ets/
├── pages/Index.ets          Pages: connect, node list, settings and sheets
├── model/Profiles.ets       Import, storage, merging and expiry checks for sources
├── model/VpnState.ets      State shared between the UI process and the VPN process
├── vpnability/VpnExtAbility.ets   Creates the TUN interface and starts the core
├── entryability/EntryAbility.ets  App entry point
└── components/              Shared components
native/clash-core/           Rust native module (wraps clash-rs and exposes it to ArkTS)
scripts/build-native.sh      Cross-compiles the Rust native module
```

## How it works

The app runs in two processes:

- **UI process** shows the pages, imports sources and merges configs. Nodes from all sources are merged with the base config bundled in the app (general settings, groups and rules), and the result is written to `config.yaml`.
- **VPN process** is started by the system after the user grants consent. It reads the merged config, creates the TUN interface and starts the core.

The VPN process writes the core status to a file at regular intervals, and the UI process uses it to show "Connecting / Connected / Failed".

## Known limitations

- Subscriptions update only while the app is open, and updated nodes take effect on the next connection. Switching to a new node during a connection requires a short disconnect.
- Subscription servers that are reachable only through a proxy cannot be downloaded, because the app's own requests always connect directly.
- Some outbound connections may time out during the first few seconds after connecting.

## License

This project is licensed under the [Apache License 2.0](LICENSE). The proxy core comes from [clash-rs](https://github.com/Watfaq/clash-rs), also under the Apache License 2.0; its source is in `native/clash-core/vendor/clash-rs/`.
