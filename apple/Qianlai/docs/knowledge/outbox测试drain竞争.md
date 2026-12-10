# outbox 测试 drain 竞争

## 对进程级单例 outbox 断言的测试：drain 与 detached 入队互为竞争者

- **场景**：测试对进程级单例 outbox（如 `CloudSyncOutbox.shared`）断言精确内容，而被测写入路径带 detached 异步入队（`Task { … }`，不依赖 actor 调度）；测试宿主跑真实 app 时，活引擎还会经 main actor 抢占 drain 同一单例。冷启动 / 全新容器 / main actor 拥塞时最容易触发。
- **症状**：settle 轮询断言偶发失败——单跑绿、全量偶炸、复跑即绿；失败点随调度漂移（同一用例的不同断言行都可能炸），看似「测试间干扰」。
- **原因**：测试自己的 drain 与被测代码的 detached 入队任务互为竞争者——任何一次 drain 都会把在途入队一并消费，「先 drain 再 settle」的结构把 settle 需要观察的内容提前吞掉。gate / main-actor 互斥只能挡 actor 上的竞争者，挡不住不依赖 actor 的 detached 任务。
- **做法**：
  1. 把前序 drain 已观察到的内容播种进 settle 累积面（已被断言消费的历史不入 seed——否则完成条件永不成立、settle 永不退出）；
  2. 断言口径按本 zone 收口后保持全强度——外 zone 残留不破坏断言，本 zone 口径不放宽；
  3. gate 到顶必须显式失败，禁止静默 ungated 降级——明确的 gate 失败远好过误导性的集合断言失败。
