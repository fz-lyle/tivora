# Tivora

[English](README.en.md)

Tivora 是一款运行在 HarmonyOS 上的 VPN 客户端，界面使用 ArkTS 开发，代理内核基于开源项目 [clash-rs](https://github.com/Watfaq/clash-rs)。应用本身不内置任何节点，用户通过订阅链接或本地配置文件导入节点。

## 界面预览

| 未连接 | 已连接 | 选择节点 |
| --- | --- | --- |
| <img src="docs/screenshots/home-disconnected.jpg" alt="未连接" width="200"> | <img src="docs/screenshots/home-connected.jpg" alt="已连接" width="200"> | <img src="docs/screenshots/nodes.jpg" alt="选择节点" width="200"> |

| 导入节点 | 设置 |
| --- | --- |
| <img src="docs/screenshots/import.jpg" alt="导入节点" width="200"> | <img src="docs/screenshots/settings.jpg" alt="设置" width="200"> |

截图中的节点名称已遮挡。

## 功能

- **一键连接**：通过系统 VPN 接口创建虚拟网卡，由内核接管全部流量并按规则分流。
- **订阅链接导入**：粘贴 Clash 订阅链接即可导入节点，同一链接再次导入即为更新。
- **本地配置文件导入**：通过系统文件选择器导入 `.yaml` / `.yml` 配置。
- **多来源并存**：导入的来源各自保存，节点合并使用，可以在“管理来源”中查看和移除。
- **订阅自动更新**：打开应用期间定时检查，订阅超过设定间隔（6 / 12 / 24 小时）后自动重新下载。下载失败或内容里没有节点时保留原有节点。
- **节点选择**：按地区标识节点，支持搜索、收藏和延迟测试。
- **断线自动重连**：网络恢复后自动重试，手动断开后停止。

应用自身的网络请求（例如下载订阅）不经过 VPN，始终直连。

## 环境要求

- DevEco Studio 与 HarmonyOS SDK（`compatibleSdkVersion` 为 5.0.5(17)）
- Rust 工具链，目标平台 `aarch64-unknown-linux-ohos`
- CMake、Ninja

## 构建

1. 编译 Rust 内核，产物会复制到 `entry/libs/arm64-v8a/`：

   ```sh
   export DEVECO_SDK_HOME=<DevEco Studio 安装目录>/sdk
   ./scripts/build-native.sh
   ```

2. 在 DevEco Studio 中打开工程，在 `build-profile.json5` 里配置自己的签名证书（仓库不包含签名信息），然后生成 HAP 并安装到设备。

首次运行时系统会弹出 VPN 连接授权，同意后即可连接。

## 目录结构

```
entry/src/main/ets/
├── pages/Index.ets          页面：连接、节点列表、设置和各个弹层
├── model/Profiles.ets       来源的导入、保存、合并与到期判断
├── model/VpnState.ets       界面进程与 VPN 进程之间共享的状态
├── vpnability/VpnExtAbility.ets   创建虚拟网卡并启动内核
├── entryability/EntryAbility.ets  应用入口
└── components/              通用组件
native/clash-core/           Rust 原生模块（包装 clash-rs，暴露给 ArkTS）
scripts/build-native.sh      交叉编译 Rust 原生模块
```

## 工作原理

应用分为两个进程：

- **界面进程**负责页面展示、导入来源和合并配置。所有来源的节点与安装包里的基础配置（通用设置、分组和规则）合并后写入 `config.yaml`。
- **VPN 进程**在用户授权后由系统拉起，读取合并后的配置，创建虚拟网卡并启动内核。

VPN 进程定期把内核状态写入文件，界面进程据此显示“正在连接 / 已连接 / 连接失败”。

## 已知限制

- 订阅自动更新只在应用打开期间进行，更新后的节点在下次连接时生效；连接过程中更换节点需要短暂断开。
- 只能通过代理访问的订阅服务器无法下载，因为应用自身的请求始终直连。
- 首次连接后的十几秒内，部分对外连接可能超时。

## 许可

本项目采用 [Apache License 2.0](LICENSE)。代理内核来自 [clash-rs](https://github.com/Watfaq/clash-rs)，同样采用 Apache License 2.0，其源码位于 `native/clash-core/vendor/clash-rs/`。
