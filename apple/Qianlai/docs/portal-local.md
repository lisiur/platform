# Qianlai 本地版 · 开发者门户配置清单

`feature/local-only` 分支（本地版，试验期）使用了全新的 App 身份标识符。真机安装与签名之前，需要在 Apple Developer 门户完成下列配置。本文档只交付清单与步骤，门户操作本身不在开发工单验收范围内。

> 试验期注记：以下资产是**试验期临时身份**。试验结束后的处置（含回切原 bundle id、App Group / 描述文件的删除与数据归属处理）由用户自理，不在开发工单范围内。

## 一、标识符清单（App ID）

| App ID | 平台 | 对应 target |
|---|---|---|
| `top.hapaul.qianlai.local` | iOS + macOS（勾双平台） | App（`Qianlai` iOS target 与 macOS target 合用同一 identifier） |
| `top.hapaul.qianlai.local.widget` | iOS | Widget extension（`QianlaiWidget`） |

门户上允许 iOS / macOS 合用一个 identifier（勾选双平台），所以 3 个签名面（iOS app / macOS app / widget）对应 2 个 App ID。

测试 target 的 bundle id 为 `top.hapaul.qianlai.localTests`，不需要在门户单独注册。

## 二、capability 清单

两个 App ID 均按此勾选（widget 无 macOS 面）：

| Capability | 配置 | 说明 |
|---|---|---|
| **iCloud / CloudKit** | 关联**既有**容器 `iCloud.top.hapaul.qianlai`，**不新建容器** | 本地账本经 CloudKit 的多设备同步沿用原容器；不新建容器 = 生产 schema 无需重新部署 |
| **Push Notifications** | 勾选 | `aps-environment` 是 CloudKit 推送兜底（远端变更唤醒同步）的必需项 |
| **App Groups** | 勾选并加入 `group.top.hapaul.qianlai.local` | App 与 widget 两面都要勾（widget 读共享套件里的快照镜像） |
| **Keychain Sharing** | 勾选并加入 `top.hapaul.qianlai.local.shared` | App 与 widget 两面都要勾（keychain access group，运行时带 team 前缀 `V45ATZDSXQ.…`） |
| ~~Sign in with Apple~~ | **不勾** | 本地版无账号体系，entitlements 已删除 `com.apple.developer.applesignin` |

macOS 侧另需沙盒相关既有项随描述文件自动带入：`com.apple.security.network.client`（CloudKit 出网）与 `com.apple.security.personal-information.location`（本地记账的位置功能）在 entitlements 中保留，描述文件需覆盖它们。

## 三、描述文件（Provisioning Profiles）×3

1. iOS App（`top.hapaul.qianlai.local`，含上述全部 capability）；
2. macOS App（同一 App ID 的 macOS 面，含 iCloud/Push/沙盒项）；
3. iOS Widget Extension（`top.hapaul.qianlai.local.widget`，含 App Group + Keychain Sharing）。

下载后按各 target 的签名设置选用；`DEVELOPMENT_TEAM`（`V45ATZDSXQ`）保持不变。

## 四、完成核对

- [ ] `top.hapaul.qianlai.local`（iOS + macOS 双平台）已建，CloudKit 关联到既有容器 `iCloud.top.hapaul.qianlai`（未新建容器）；
- [ ] `top.hapaul.qianlai.local.widget` 已建；
- [ ] App Group `group.top.hapaul.qianlai.local` 已建，两个 App ID 均已勾选；
- [ ] Keychain Sharing `top.hapaul.qianlai.local.shared` 两个 App ID 均已勾选；
- [ ] Push Notifications 两个 App ID 均已勾选；
- [ ] 未勾选 Sign in with Apple；
- [ ] 3 份描述文件已生成并可用于真机签名。
