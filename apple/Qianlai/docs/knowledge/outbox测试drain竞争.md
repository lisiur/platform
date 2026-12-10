# outbox 测试 drain 竞争

## 对进程级单例 outbox 断言的测试：drain 与 detached 入队互为竞争者

- **场景**：测试对进程级单例 outbox（如 `CloudSyncOutbox.shared`）断言精确内容，而被测写入路径带 detached 异步入队（`Task { … }`，不依赖 actor 调度）；测试宿主跑真实 app 时，活引擎还会经 main actor 抢占 drain 同一单例。冷启动 / 全新容器 / main actor 拥塞时最容易触发。
- **症状**：settle 轮询断言偶发失败——单跑绿、全量偶炸、复跑即绿；失败点随调度漂移（同一用例的不同断言行都可能炸），看似「测试间干扰」。
- **原因**：测试自己的 drain 与被测代码的 detached 入队任务互为竞争者——任何一次 drain 都会把在途入队一并消费，「先 drain 再 settle」的结构把 settle 需要观察的内容提前吞掉。gate / main-actor 互斥只能挡 actor 上的竞争者，挡不住不依赖 actor 的 detached 任务。
- **做法**：
  1. 把前序 drain 已观察到的内容播种进 settle 累积面（已被断言消费的历史不入 seed——否则完成条件永不成立、settle 永不退出）；
  2. 断言口径按本 zone 收口后保持全强度——外 zone 残留不破坏断言，本 zone 口径不放宽；收口检查放 settle 返回后的累计结果上做 zone 过滤断言，不放 `done`——`done` 只放真正的完成条件：只增不减的累计面上判空，任何残留都会让 `done` 永假、settle 空转烧满超时预算，失败被伪装成超时；
  3. gate 到顶必须显式失败，禁止静默 ungated 降级——明确的 gate 失败远好过误导性的集合断言失败。

## 根治口径：让测试宿主不激活引擎（断言侧 gate 整类的替代）

- **场景**：断言侧仪式（main-actor gate、seed、purge、zone 收口）反复加码后单例 outbox 断言在全量下仍偶发红，且 gate 自身开始成为新失败面（main actor 拥塞时等不到 actor 超时响铃）——说明真正的竞争者是测试宿主进程里活着的同步引擎，不是测试自己的入队，断言侧修不完。
- **症状**：全量下 outbox 断言仍偶发红、复跑即绿；gate 超时响铃；测试宿主进程日志里出现引擎激活行（`engine starting` / 引擎创建日志）。
- **原因**：断言侧仪式只让断言「在竞争下尽量存活」，不消除竞争者。单例 outbox 全仓唯一的引擎侧 drain 方是同步引擎：测试宿主跑真实 app 时引擎被正常激活，启动期补发加每次入队的 requestTick 都经 main actor 持续 drain 同一单例——任何断言结构都挡不住这条 drain 路径本身。
- **做法**：让测试宿主不激活引擎，一个缝消掉全部引擎侧竞争者：
  1. 在引擎激活调用点加测试宿主门控，判定用类存在性检查 `NSClassFromString("XCTestCase") != nil`——不用 `XCTestConfigurationFilePath` 环境键（已废弃且键名随 Xcode 版本漂移）；测试宿主进程必然装载 XCTest 框架而生产进程不装载，门控生产恒 false，运行时行为零变化；
  2. 跳过激活时打一行可断言日志（如 `activate: skipped (test host)`）——全量日志里该行在案、引擎创建行零行即为门控生效的取证口径；
  3. 配「引擎未激活」tripwire：引擎加只读 `engineActive` 计算属性，相关测试断言其为 false——门控将来被拆/绕过时立刻响铃，零运行成本，优于任何负载依赖的复现判据；
  4. 门控生效后，断言侧仪式只保留与引擎无关的部分（写路径自身的 detached 入队、跨测试 detached 残留）；与引擎竞争相关的 gate/超时结构一并删除，不留死代码。
