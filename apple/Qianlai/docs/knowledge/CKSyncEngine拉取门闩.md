# CKSyncEngine 拉取门闩

## 定时 fetchChanges 当兜底必然静默空转

- **场景**：CKSyncEngine 应用出现「远端写入后本端不及时刷新」，评估或实现定时拉取兜底时。
- **症状**：定时 `fetchChanges()` 每次都「成功返回但零数据」（will/did 同毫秒，日志 `no zone IDs needing to be fetched`）；用户观察「切走再切回应用才刷新」（应用激活通知命中门闩才真拉）。
- **原因**：引擎内部持有「需拉取」门闩，仅两种事件置位——CloudKit 推送到达、应用激活/前台通知（macOS `willBecomeActiveNotification` / iOS `willEnterForegroundNotification`）。`fetchChanges()`（含按 zone scope 形式）只拉已置位的 zone，未置位时静默 no-op。Apple 未记载，三份独立外部证据（lilback FB25319128、pointfreeco/sqlite-data Discussion #554、steipete/CodexBar）。
- **做法**：兜底拉取不赌引擎门闩：用自有 server change token 直接问服务器——`databaseChanges(since:)` 轻量差异拿变化 zone 清单（含新增与删除），再逐 zone `recordZoneChanges` 取内容，落库走与引擎事件共享的 apply 路径；token 全内存态、每 launch 重新播种即可（与引擎 token 空间独立，重复交付按 recordName 幂等无害）。判定判据：任何「定时 fetchChanges 当兜底」的方案在该机理下必不达成验收标准；推送通道可靠性未知时，兜底必须与推送解耦才能锁定时限保证。

## 冷启动激活前移：引擎创建必须早于唯一一次激活通知

- **场景**：应用在 SwiftUI `.task` 等晚于应用激活的时机才创建/激活引擎时。
- **症状**：冷启动时其他设备先写入的数据不出现，切走再切回才刷出来——启动那一次激活通知在引擎创建前已发完，引擎没吃到。
- **原因**：激活通知只被已存在的引擎监听；引擎创建晚于 macOS `applicationDidFinishLaunching` 之后的 willBecomeActive，门闩无人置位，启动拉取为 no-op。
- **做法**：macOS 在 AppDelegate `applicationDidFinishLaunching` 内激活引擎（数据库依赖在该时机已就绪就同步打开），晚置路径保留为幂等后路；可判定证据 = 冷启动日志出现引擎激活后紧跟 fetch 事件序列、早于任何窗口交互。若激活触发仍不可靠，回到上一条的探针兜底，不赌单一触发源。
