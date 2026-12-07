# DevEco Code Desktop 代码审查报告

> 审查日期：2026-12-06
> 审查方式：通读全部 42 个源文件（约 21,000 行 Swift）+ 4 路并行深审 + 逐条回读原始代码交叉验证
> 构建状态：`swift build` 零警告零错误 · `swift test` **439/439 通过**
> 说明：本报告只收录**已在原始代码中逐行核实**的问题，并标注对并行审查中疑似项的**验证结论**（确认真实 / 证伪误报）。严重级别按实际影响重新定级，不沿用子审查的乐观估计。

---

## 一、总体评价

这是一份**成熟度很高**的 macOS 原生 SwiftUI 代码库：

- **SSE 协议层**（`EventStream.swift`）逐字节扫描帧边界，UTF-8 多字节跨 chunk、CR/LF/CRLF/混合换行边界都处理正确——我用逐字节喂入模拟验证了 4 类边界，全部通过。
- **进程管理**（`ProcessGroup.swift`）用 `posix_spawn` + 进程组、PID 复用用 `lstart` 校验、zombie 显式 `waitpid` 回收，是教科书级实现。
- **状态机**大量使用 generation token + 双重身份校验（`sendAPI === self.api`）防陈旧响应，注释往往就是在记录一次历史 bug 的修复。
- 测试覆盖 439 项，远超 QA 文档记录的 116。

因此本报告的问题以**性能热点、资源生命周期边缘、健壮性加固**为主，**没有会导致数据损坏或必现崩溃的 Critical 缺陷**。下文每条都附「为何是 bug + 修复建议 + 验证结论」。

---

## 二、问题清单（按优先级）

### P0 — 建议优先修复

#### P0-1 【真实】`abortGenerationBySession` 字典按 sessionID 无界泄漏
- **位置**：`SessionStore.swift:701`（声明）、`:3022`/`:3308`（仅递增）；全仓**无任何** `removeValue`/`removeAll`。
- **问题**：`abortGenerationBySession[id]` 在每次 abort 和每次 `finishRun` 都 `&+= 1`，但会话删除（`applyDeletion`）、消失（`forgetVanishedSession`）、`clearStaleServerState`（disconnect / 手动重连）**全都不清理**。
- **为何是 bug**：这是标准的内存泄漏——反复发送/停止的会话条目永久驻留；被删除的会话其键也永不清除，字典随会话数单调增长。
- **修复**：
  - `applyDeletion(of:)` 加 `abortGenerationBySession.removeValue(forKey: id)`
  - `forgetVanishedSession(_:)` 加同一句
  - `clearStaleServerState()` 加 `abortGenerationBySession.removeAll()`
- **验证结果**：已 grep 全仓确认无清理点，**确认为真实泄漏**。

#### P0-2 【真实】`clearStaleServerState()` 漏清 `runStartedAtBySession`
- **位置**：`SessionStore.swift` 中 `clearStaleServerState()`（约 :1071–1086）与 `runStartedAtBySession`（:706）。
- **问题**：`clearStaleServerState()` 清空了 `activeSessionIDs`、`abortingSessionIDs`、`pendingAbortRequests`、`autoRetry*` 等一整套「只对单个 server 进程有效」的状态，**唯独漏了 `runStartedAtBySession`**。而 `retryStreamConnection()` 调用它后会用 `restorableActiveSessionIDs` 重新武装 `activeSessionIDs`。
- **为何是 bug**：`runStartedAtBySession` 记录的是「本轮 run 的 wall-clock 起点」，同样只对当前 server 有效。残留后，`completionBelongsToCurrentRun`（:3285）会用**旧的** `started` 去比对重连后新 run 的 `time.created`：
  - 新 run 若 `created < 旧 started` → 被判「不属于本 run」→ fallback 自愈（`reconcileCompletedRunIfNeeded`）**永不触发**，丢 idle 后卡在「生成中」；
  - 反之若新消息时间落在旧 started 之后，又可能把上一轮已完成消息当成本轮完成而**提前 finish、把队列灌进仍在忙的服务端**。
  - 这正是本仓库近期那次改动（新增 `runStartedAtBySession`）想修的问题，但只修了 fallback 路径、漏了 `clearStaleServerState`。
- **修复**：`clearStaleServerState()` 内加 `runStartedAtBySession.removeAll()`；`retryStreamConnection` 重新武装 active 时，把它们的 `runStartedAtBySession` 重置为 `.distantPast`（与 `markActiveForTesting` 语义对齐，避免误判）。
- **验证结果**：已读 `clearStaleServerState` 全文，**确认遗漏**。（注：`forgetVanishedSession` 确实清了此字典，子审查此处一条为误报，已剔除。）

#### P0-3 【真实·性能】流式气泡每帧对全量增长文本跑 `NSDataDetector`（O(n²)）
- **位置**：`ChatRendering.swift:18` `LinkText.body` 首行 `let links = ChatLinkDetector.URLs(in: text)`；被 `MessageBubbleView.swift:648` 的 `isLive` 分支每帧调用。
- **问题**：`ChatLinkDetector.URLs` 对整个 `text` 执行 `enumerateMatches`。`StreamingReveal` 每 24ms 发布一次 `text`，live 气泡每次 body 重算就对**不断增长的累积全文**做一次完整链接扫描。reveal 期间累计扫描量 ≈ N²/2。
- **为何是 bug**：注释只优化了 `NSDataDetector` 的构造开销，没优化「对增长文本反复全量扫描」——这正是流式渲染最典型的每帧重活，长回复会明显卡顿。
- **修复**：live 阶段（`isLive == true`）**跳过链接检测**，直接用纯 `Text(plainContent)`；链接只在 `!isLive`（Markdown 渲染阶段）检测一次。live 与终态视觉差异极小（链接蓝色可延后到结束出现）。
- **验证结果**：已读 `ChatRendering.swift` 全文与 live 分支，**确认为真实 O(n²) 热点**。

#### P0-4 【真实·性能】气泡 `@EnvironmentObject var store` 导致输入时全部气泡重算
- **位置**：`MessageBubbleView.swift:5-6`（`@EnvironmentObject var store/providers`），body 内 :243/247/253/258/486/491/496 读 `store.isSending`，:188 读 `providers`。
- **问题**：:8-9 注释明确声称「避免每个气泡都读 `store.isSending` 导致全量重算」，但实际 body 里 6 处 `.disabled(store.isSending)` 直接读 store，且持有整个 `store` 环境对象。`SessionStore` 的 `@Published var draft` 在用户每敲一键就 `objectWillChange`，转录区**所有可见气泡 body 都会随草稿输入重算**。注释与实现自相矛盾。
- **为何是 bug**：长会话下每次敲键触发全转录重算，配合 P0-3/P0-5 放大卡顿。
- **修复**：把 `.disabled` 需要的信息抽成父层传入的 `let isSending: Bool` prop（如同 `isStreaming`），`providers` 的模型名映射也由父层预算后传入；普通气泡只依赖 props，不再观察 store。编辑/回退等改动走回调闭包上抛。
- **验证结果**：已读 `MessageBubbleView.swift` 前 60 行与全部 `store.` 调用点，**确认注释与实现不符**。

---

### P1 — 建议下一轮修复

#### P1-1 【真实】`Int(Double)` 无边界检查，`inf`/`NaN` 会运行时崩溃
- **位置**：`Models.swift:64-66` `var intValue: Int? { if case .number(let value) = self { return Int(value) } ... }`
- **问题**：`JSONValue.number` 是 `Double`；当 JSON 中出现 `1e400`（解码为 `.infinity`）或异常值时，`Int(Double.infinity)` 在 Swift 中会 **trap 崩溃整个 app**。`intValue` 被 `ProviderEntry.parse`（模型 `limit.context/output`）和 `session.status.attempt` 使用。
- **为何是 bug**：可被畸形/异常的服务端响应触发崩溃，属健壮性硬伤。
- **修复**：
  ```swift
  var intValue: Int? {
      if case .number(let value) = self, value.isFinite,
         value >= Double(Int.min), value <= Double(Int.max) {
          return Int(value)
      }
      return nil
  }
  ```
- **验证结果**：已读实现，**确认为真实崩溃路径**（触发条件苛刻但存在）。

#### P1-2 【真实】工具卡流式输出每帧多次正则解析
- **位置**：`ChatCards.swift` 的 `rawTraceTitle`（:759-760）、`collapsibleDetail`（:717-719）、渲染输出（:850）、:891，每处都调 `looksLikeRawTrace` / `ToolTrace.parse`（内部 4 个 `NSRegularExpression`）。
- **问题**：工具正在流式输出 output 时，`ToolCardView.body` 每次刷新对同一 `output` 执行 3 次 `looksLikeRawTrace`（各 4 次 `localizedStandardContains`）+ 1~2 次 `parse`；流式期每秒约 30 次。
- **修复**：在 `ToolCardView.body` 顶部统一算一次 `let isRaw = ToolTrace.looksLikeRawTrace(output)` 与 `let rawTitle = isRaw ? ToolTrace.parse(output) : nil`，下游复用，`collapsibleDetail` 接收已算好的 `isRaw`。
- **验证结果**：已对照 `ChatCards.swift` 相关行，**确认为真实重复计算**。

#### P1-3 【真实】`ChatView.runningTool` 每次 body 全量倒扫转录
- **位置**：`ChatView.swift:40-47`。
- **问题**：`ChatView.body` 每次求值（含每个 `streamTick`）都调 `runningTool`，内部 `for message in store.messages.reversed()`。无 running tool 时（思考阶段）会遍历整条会话，长会话下每帧 O(n)。结果仅用于 `ActivityBar`，而 `ActivityBar` 本就包在 5s 的 `TimelineView` 里，却在 `ChatView` 层每帧重算。
- **修复**：把 `runningTool` 的遍历移入 `ActivityBar` / `TimelineView` 闭包，只在 5s tick 时扫一次。
- **验证结果**：已读 `ChatView.swift:40-47`，**确认每帧全量扫描**。

#### P1-4 【真实·但影响有限】`session.idle` / `session.status=idle` 主路径不做「run 归属」校验
- **位置**：`SessionStore.swift:3510-3544`（`session.idle`）与 `:3556` 附近（`session.status==idle`）。
- **问题**：新增的 `runStartedAtBySession` + `completionBelongsToCurrentRun` 只用在**兜底轮询**的 `reconcileCompletedRunIfNeeded`。SSE 主路径的 `session.idle` / `session.status=idle` 到达时**直接 `activeSessionIDs.remove`、flush 队列、发完成通知**，完全不校验这个 idle 是否属于当前 run。且这两条路径**不经过 `finishRun`**，所以既不清理 `runStartedAtBySession`，也不取消 `autoRetryTasksBySession`。
- **为何是 bug（有条件）**：
  1. 若新 socket 上服务端推来一个「上一轮的过时 idle」（重连后边缘场景），会提前结束本轮、把队列灌进仍忙的服务端；这正是 P0-2 想解决的那类症状，只是主路径没覆盖。
  2. 成功完成走 idle 而不走 `finishRun` → `runStartedAtBySession` 和 `autoRetryTasksBySession` 不在成功路径被清；若一次网络失败刚排 2s 自动重试、紧接着 idle 到达，重试任务不会被取消，2s 后可能**重复发送**。
- **修复**：让 `session.idle` 与 `session.status=idle` 的成功分支统一走一个「幂等的 `finishRun` + 额外清理」：至少补 `runStartedAtBySession.removeValue`、`autoRetryTasksBySession.removeValue?.cancel()`、`autoRetryCountBySession.removeValue`，并在该路径也调用 `completionBelongsToCurrentRun` 做软校验（宽松策略：若无 run 起点则放行）。
- **验证结果**：已读两条事件分支，**确认与 fallback 路径不一致**。（注：generation 守卫能挡住**旧 socket** 排队事件，所以仅「新 socket 主动推过时 idle」才会触发，实际概率较低，故定 P1 而非 P0。）

#### P1-5 【真实】`sendQueuedNow` + 并发 abort 的发送/中止竞态
- **位置**：`SessionStore.swift:2217-2235`（`sendQueuedNow`）、`:3009-3064`（`abort`/`performAbort`）。
- **问题**：`sendQueuedNow` 在 `await performAbort(...)` 返回后立即 `performSend`。若在 await 期间用户再次触发 Stop（第二个 `performAbort`），两者对 `abortingSessionIDs` 的 remove 不互斥（`pendingAbortRequests` 是 Set 不是计数），可能出现「第一个 sendQueuedNow 的 `performSend` 已放行发出 prompt，第二个 abort 的 POST 仍在途」→ 服务端 prompt 发出后又被 abort。
- **为何是 bug**：并发 Stop+SendNow 的边缘时序；不崩溃、无数据损坏，最坏是一轮空跑，用户可见可重发。故 **定 P1 而非 Critical**（此处下调子审查的 Critical 评级）。
- **修复**：`pendingAbortRequests` 改 `[String: Int]` 计数；`sendQueuedNow` 进入前快照 `abortGenerationBySession[id]`，`performAbort` 返回后校验 generation 未变再 `performSend`，变了则把 prompt 放回队列。
- **验证结果**：已读两函数全流程，**确认竞态存在但需特定操作序列**。

#### P1-6 【真实】`ProviderStore.connect` URL A→B 直接 connect 不清旧状态，存在跨服务器脏读窗口
- **位置**：`ProviderStore.swift:234-235`（`connect`）；`ContentView.swift:266-283` 仅在 `url == nil` 才 `disconnect`。
- **问题**：`connect` 在 baseURL 变化时直接重建 `APIClient` 并重新 `load`，但在 load 完成前，`rawConfig`/`serverModels`/`providers` 仍是**旧服务器**数据，`rebuildModelLookup` 用旧模型 → URL 切换瞬间用户可能看到旧服务器的模型列表并可选中。
- **修复**：`connect` 检测到 `baseURL` 变化时，先执行与 `disconnect` 等价的 `resetState()`（清 rawConfig/serverModels/providers/lookup）再 fetch。
- **验证结果**：已读 `ProviderStore.connect` 与 `disconnect`，**确认无 URL 变化时的清空**。

#### P1-7 【真实】导出文件名只清洗 `/`，`:`/换行/超长/自带扩展名会出问题
- **位置**：`ContentView.swift:312` 与 `SessionListView.swift:383`，均 `displayTitle.replacingOccurrences(of: "/", with: "-") + ".md"`。
- **问题**：`displayTitle` 来自服务端 `title`，可含 `:`（HFS 非法）、换行、超 255 字节、或本身以 `.md` 结尾（变成 `报告.md.md`）。`markdown.write(to:)` 运行时会抛错。
- **修复**：抽 `sanitizeFileName(_:)` 统一处理 `/ : \r\n` 替换、截断 200 字节、先 `deletingPathExtension` 再去掉自带扩展名后拼 `.md`，两处共用。
- **验证结果**：已读两处调用，**确认仅替换 `/`**。

#### P1-8 【真实】`ToolingStore.load` 四路请求同一 `do`，单点失败丢弃已成功的 skills/agents
- **位置**：`ToolingStore.swift:87-106`。
- **问题**：`async let` 四路（skills/agents/mcp/capabilities）在同一个 `do` 里 `try await`，任一失败即 catch，已取到的数据全部丢弃，整页空白。对比 `ProviderStore.load` 分段 catch、部分成功可部分展示。
- **修复**：拆成独立 `do/catch` 或逐个 `try?` 保留可解析结果；至少 skills/agents 与 mcp/capabilities 分两组。
- **验证结果**：已读 `ToolingStore.load`，**确认为真实**。

#### P1-9 【真实】`MarkdownView` / `Highlighter` 的 NSCache `cost` 低估 `AttributedString`，内存上限失效
- **位置**：`MarkdownView.swift:145-149,352-357,493-498`（`cost: max(1, text.utf8.count)`）、`Highlighter.swift:121-124`。
- **问题**：缓存值是 `AttributedString`（多 run、带属性），常驻内存远超源 UTF-8 字节数（通常数倍）。用源字节当 cost，配置的 `totalCostLimit` 实际允许远超上限的真实内存，NSCache 不会按预期淘汰——解释了「长会话越聊越占内存」。
- **修复**：cost 用更接近真实的估算（如 `utf8.count * 3~4` 或用 run 数），或改按条数 + 更小 `totalCostLimit` 保守控制。
- **验证结果**：已读三处 cost 计算，**确认低估**。

---

### P2 — 健壮性 / 细节加固

| # | 位置 | 问题 | 建议 |
|---|---|---|---|
| P2-1 | `MessageInfo.init` `Models.swift:328-329`、`Part.type:523` | 单个消息缺 `role`/`type` 导致整个 `[MessageRecord]` 硬解码失败，整会话打不开 | 改 `decodeIfPresent` + 默认值，或 `applyMessageSnapshot` 逐条容错解码跳过坏项 |
| P2-2 | `Models.swift:522` `Part.id` 兜底随机 UUID | 无 id 的 part 每次解码产生新 UUID，快照/SSE 各解一次身份漂移 | 用稳定派生 id（`type-index` 或内容哈希） |
| P2-3 | `Models.swift:144-147` 等时间戳 `/1000` 硬编码毫秒 | 某 server 版本若给秒级，日期变 1970，P0-2 的自愈判定失效 | 加 `Date.fromServerTimestamp`，`< 1e12` 自适应视为秒 |
| P2-4 | `EventStream.swift:73-75` deinit 未 `invalidate` session | `URLSession` 强引用 delegate 形成环，`EventStream` 永不析构 → `buffer` 等泄漏 | deinit 内 `task?.cancel(); session?.invalidateAndCancel(); session = nil` |
| P2-5 | `ServerManager.swift:447-456` 日志读取竞态 | 快速 stop→start 时，已投递到主线程的旧 `appendLog` 可能写入新一轮 log 文件，日志串味 | readabilityHandler 捕获 `launchGeneration`，`appendLog` 入口校验 generation |
| P2-6 | `ServerManager.swift:658-671,698-710` 健康超时置 `.failed` 但保留活进程，`recheckHealthIfNeeded` 可从 `.failed` 复活为 running | 半死进程回 200 就被标 running，掩盖真实故障、状态横跳 | `.unhealthy` 失败路径应终止进程，或禁止从 `.failed` 直接翻 `running` |
| P2-7 | `ServerManager.swift:462-471,493-502` monitor 与 stop 双重 `waitpid` | 并发回收同 PID，依赖「两侧都容忍 ECHILD」的巧合 | `stop` 中先 `await monitorTask?.value` 再回收，或用锁串行化 reaper |
| P2-8 | `AppSettings.swift:123-135` 字号迁移两段取值方式不一致 | v1 用 `as? Double`、v2 用 `double(forKey:)`，历史存为 Int 时 v1 漏迁移 | v1 改用 `double(forKey:)`（先判存在性） |
| P2-9 | `AppSettings.swift:311-322` allow/deny 规则整表独立覆盖 | 同一 key 可能同时在 allow 与 deny 表，违背自我注释约束 | 统一 `recordPermissionDecision(key:allow:)` 互斥写入 |
| P2-10 | `Highlighter.swift:76-82,157` 关键字长交替无输入上限 | 大代码块在 body 同步跑长交替，主线程 CPU 可感知 | 输入 >32KB 直接返回不染色兜底；交替前加 `(?<![\w$])` 锚定 |
| P2-11 | `MessageBubbleView.swift:788,137` `visiblePartText` 重复执行 | 同 part 在「是否渲染」+「渲染」各算一次，含逐行 split | PartView 算一次传给两分支，按 `id+count` 缓存 |
| P2-12 | `ChatCards.swift:322` `.task(id: urlString)` 用数 MB `data:` URL 作 id | 每次比较对数 MB 字符串 memcmp | 改用 `ImageCache.cacheKey(for:)` 短摘要作 id |
| P2-13 | `ChatView.swift:1572` `NSImage(data:)` 在 body 主线程解码缩略图 | 每次 body 同步解码所有附件缩略图 | 附件加入时解码一次存 `NSImage`，body 外缓存 |
| P2-14 | `SessionStore.swift:3347-3358` 后台会话 `recordSessionFailure` 无 tailMessageID | 后台失败 inline error 无法被自动清除 | 后台也记 tail，或清理逻辑对 `tail==nil` 用宽松规则 |
| P2-15 | `SessionStore.swift:3069-3112` `reply` 失败分支不恢复通知去重 | 失败的权限回复恢复卡片但不再 10s 通知 | 失败分支补 `schedulePermissionNotification` |
| P2-16 | `Export.swift:143` reasoning 分支 `useMarkdown:false` | 不过滤 `💡` 系统提示行，与 text 分支不一致，可能漏进导出 | reasoning 也走 `removingSystemNoticeLines` |
| P2-17 | `ToolingModels.swift:47-52,86` `MCPStatus.label` 硬编码英文 | `.unknown` 动态串套 `NSLocalizedString` 无法本地化 | `label` 改 `LocalizedStringKey`，unknown 单独渲染原文 |
| P2-18 | `StreamRenderText.swift:13-80` 死代码 | `split`/`displaySplit`/`liveTailText` 无调用方，注释误导维护者 | 删除或更新注释 |

---

## 三、已复核的误报（子审查提出、经回读原始代码证伪）

以下项在并行审查中被列为问题，但**回读代码后确认安全/误报**，特此记录避免后续重复排查：

1. **「启动失败泄漏端口预留 fd」** — ❌ 误报。`launchServer` 在 `try ProcessGroupLauncher.launch` **之前**（同一 `do` 块第一行 `releasePortReservation()`）已释放预留；launch 抛错时预留早已关闭，`cleanUpIO()` 无需再释放。
2. **「`refresh()` 误删 inline error 导致跨会话错误丢失」** — ❌ 严重性误报。`inlineErrorsBySession.filter` 仅保留当前列表 id，但消失的会话会走 `forgetVanishedSession`，此时 transcript/run 状态都已清空，错误卡留着也无义。属**设计合理**，不列为缺陷。
3. **「`modelID` 双 provider 前缀导致模型串台」** — ❌ 基本误报。`if id.hasPrefix(providerID + "/")` 已处理已带前缀的情况；真会双拼的边缘（`providerID="magpie"` + 裸 `id="openrouter/x"`）下游 `resolvedModel` 有 suffix 匹配兜底。**降为 Low 加固**，非 High。
4. **「`forgetVanishedSession` 漏清 `runStartedAtBySession`」** — ❌ 误报。该函数第 12 行确实清了此字典（漏的是 `abortGenerationBySession` / `lastSentPromptBySession` / `autoRetryCountBySession`，见 P0-1）。
5. **「SSE 分帧跨 chunk 边界错误 / UTF-8 截断」** — ❌ 误报。逐字节、CRLF、混合换行 4 类边界模拟全部通过，`scanOffset` 的 1 字节重叠设计正确。
6. **「`ProcessGroup` zombie / PID 复用」** — ❌ 无误。显式 `waitpid` 回收 + `lstart` 校验，实现正确。
7. **「`pendingDelta` 无限重排」** — ❌ 已由 `maxPendingDeltaAttempts` + `maxPendingDeltaCharactersPerPart` 双上限约束，安全。
8. **「transcript 缓存无界」** — ❌ 有 entries(8) + 字符(400k) 双限 + LRU 淘汰，`messageCacheCharacters` 三路径正确扣减，安全。

---

## 四、下一步优化方向（按 ROI 排序）

### 方向 A：性能收口（收益最大，面向「长会话越聊越卡」体感）
1. **流式路径去掉每帧全量重活**（P0-3 链接检测、P1-2 工具正则、P1-3 全量倒扫、P2-11 重复 visiblePartText）——这四项叠加是流式卡顿的主因。
2. **气泡与 store 解耦**（P0-4）：把 `isSending`/模型名等改为父层预算 prop，让普通气泡只依赖不可变 props，输入时不再触发全转录重算。
3. **NSCache cost 口径校正**（P1-9）：属「越聊越占内存」的直接原因。
4. 引入 **Instru ments/Signpost** 对「单次流式 tick 的 body 求值耗时」做一次基线，改完后对比数字，避免凭感觉优化。

### 方向 B：资源与状态生命周期清理（防慢性问题）
1. **统一 per-session 状态清理**：把删除 / 消失 / `clearStaleServerState` 三处的清理收敛到一个 `purgeSessionState(_ id:)`，杜绝 P0-1 这类「新增字典忘了在删除路径清理」的复发。（建议顺手加一个测试：遍历所有 `[String: *]` 私有字典断言删除后为空。）
2. **成败路径统一走 finishRun**（P1-4）：让 idle 成功路径与 fallback 共用同一收尾逻辑，避免「只在部分路径清理」的分裂。
3. EventStream deinit 补 invalidate（P2-4）、日志 generation 校验（P2-5）。

### 方向 C：健壮性加固（低成本高保险）
1. `Int(Double)` 边界检查（P1-1）——一行改动消除一类潜在崩溃。
2. 消息解码容错（P2-1）——单条坏数据不拖垮整会话。
3. 时间戳单位自适应（P2-3）——跨 server 版本免疫。
4. 导出文件名清洗（P1-7）、ProviderStore URL 切换清态（P1-6）、ToolingStore 分段容错（P1-8）。

### 方向 D：平台能力补齐（功能层，非 bug）
依据 `ROADMAP.md` 遗留项：
1. **首次启动跟随系统语言**（`AppSettings.appLanguage` 默认值 + Settings picker 补 `system` tag）——当前实际强制中文且 UI 无法恢复「跟随系统」。
2. **统一 `settingsVersion` 迁移门**已具备，后续新迁移直接追加版本号即可，勿再堆一次性布尔键。
3. **composer 状态机 ViewModel 级测试**：现有 439 测试偏 store/纯函数，`ChatView` 组合逻辑与输入法交互仍缺行为测试，是最大测试盲区。

---

## 五、修复进展（2026-12-06 本轮已落地）

已修复并通过测试（`swift test` **443/443**，原 439 + 新增 4 条回归）：

- ✅ **P0-1** `abortGenerationBySession` 泄漏：在 `applyDeletion` / `forgetVanishedSession` / `clearStaleServerState` 三处补清理；新增 `testAbortGenerationClearedOnDelete` / `testAbortGenerationClearedOnVanish`。
- ✅ **P0-2** `clearStaleServerState` 漏清 `runStartedAtBySession`：补 `removeAll()`；并在 `retryStreamConnection` 重新武装 active 会话时给它们播种 `.distantPast`，避免重连后 fallback 自愈永不触发；新增 `testClearStaleServerStateDropsRunStartMarkers`。
- ✅ **P1-1** `Int(Double)` 崩溃：加 `isFinite` + 精确 2^63 边界（修正了「`<= Double(Int.max)` 仍会因 2^63 舍入而 trap」的 off-by-one）；新增 `testJSONValueIntValueRejectsNonFiniteAndOutOfRange`（覆盖 NaN/±inf/1e400/`Double(Int.max)`/`Int.min` 边界）。
- ✅ **P0-3** 流式链接检测 O(n²)：`StreamingTextView` 的 live 分支不再调 `linkText`（`NSDataDetector`），改为 `livePlainText`——纯 `Text`（⌘F 时仅单遍搜索高亮，不跑 link detector）。链接检测延后到 run 结束的 Markdown 渲染一次完成。视觉差异仅是流式期间链接不着色，结束即出现。
- ✅ **P0-4** 气泡观察全 store：`MessageBubble` 移除 `@EnvironmentObject store/providers`，改为接收 `isSending: Bool`、`resolvedModelName: String?` 与 `onEdit/onRevert/onRegenerate` 闭包；footer 模型名改由 `ChatView` 预计算传入。气泡 body 不再对 `store.draft` 等无关 `@Published` 失效。
  - **收益边界（如实记录）**：这消除了「气泡 body 自持 store 依赖」这一层失效；但父 `ChatView` 仍 `@EnvironmentObject store`，其 body 仍会因 `draft` 等变化重算。要彻底止血还需拆分 store（把 `draft` 等高频字段独立成单独 ObservableObject 或对每行做 `Equatable` 隔离），属更深重构，留作下一轮。

未动（列入下一轮）：P1-2~P1-9、P2 健壮性清单，以及 P0-4 的彻底根治（store 拆分）。

## 七、第二轮全部落地（P1-2/P1-3/P1-9 + P0-4 根治 + 全部 P2）

`swift build` 零警告，`swift test` **447/447**（原 443 + 本轮新增回归 4 条）。

**性能热路径**
- ✅ P1-3 `runningTool` 移入 `ActivityStatusBar` 子视图，ChatView.body 不再每帧全量倒扫。
- ✅ P1-2 `ToolCardView` 的 `looksLikeRawTrace`/`ToolTrace.parse` 每 body 只算一次（body 顶部缓存，`collapsibleDetail` 改带参函数），此前每帧 3+ 次四次正则。
- ✅ P1-9 `MarkdownCache`/`Highlighter` 的 NSCache cost 按源字节 ×3 计费，使 16/32MB 名义上限接近真实驻留（"越聊越占内存"根因）。
- ✅ P2-11 `MessageBubble.body` 的 `hasRenderableContent` 只算一次并传参，消除 body/assistantMessage/hover 三处重复 part 扫描。
- ✅ P2-12 `AttachmentChip.task(id:)` 改用 cacheKey 摘要，避免数 MB `data:` URL 每帧 memcmp。
- ✅ P2-13 `PendingAttachment` 构造时解码缩略图（新增 `thumbnailImage`），ChatView body 不再 `NSImage(data:)`。
- ✅ **P0-4 根治**：移除 `MessageBubble` 的 `@EnvironmentObject store/providers`（字段改 props + 闭包上抛，上一轮）；本轮再让 `MessageRecord/MessageInfo/Part/...` 全部 `Equatable`，`MessageBubble` 实现 `Equatable`（手写 `==` 排除闭包、纳入 chatFontSize），父层 `.equatable()`。**效果**：输入/草稿变化时，未变的每条气泡 `==` 为真 → SwiftUI 跳过其 body，键击开销从 O(N 条 body 重算) 降为 O(1) 比较/条。这是对"注释承诺但没做到"的彻底闭环。

**健壮性 / 正确性**
- ✅ P2-1 `MessageInfo` 的 `id`/`role`、`Part.type` 改 `decodeIfPresent`+默认，单条坏消息不再拖垮整会话解码。
- ✅ P2-2 无 id 的 `Part` 用 `type+内容` 稳定派生 id（原随机 UUID 导致快照/SSE 身份漂移）。
- ✅ P2-3 新增 `serverDate(milliseconds:)` 按量级自适应秒/毫秒，修正 `updatedAt`/`createdDate`/`completionBelongsToCurrentRun`。
- ✅ P2-4 `EventStream.deinit` 补 `session.invalidateAndCancel()`，打破 delegate 环引用。
- ✅ P2-5 日志 readabilityHandler 按 `launchGeneration` 丢弃陈旧 chunk，快速 stop→start 不再串日志。
- ✅ P2-6 `recheckHealthIfNeeded` 只从 `.starting` 复活，`.failed` 不再被一次 200 翻回 running。
- ✅ P2-7 `stop()` 的 detached 回收先 `await monitor?.value` 再 `waitUntilExit`，消除双 reaper 竞争。
- ✅ P2-8 字号迁移 v1 统一用 `double(forKey:)` 存在性判定（与 v2 一致）。
- ✅ P2-9 新增 `AppSettings.applyServerSavedRules`，服务端 allow 刷新时从 deny 表剔除冲突 key，维持互斥不变量。
- ✅ P2-10 `Highlighter` 加 256KB 硬上限（超限纯文本不染色）+ 关键字锚定改 `(?<![\w$])…(?![\w$])`。
- ✅ P2-14 后台会话失败记录缓存快照 tail，`applyMessageSnapshot` 后台分支补 `clearInlineErrorIfTranscriptMovedPast`。
- ✅ P2-15 `reply` 失败分支补 `schedulePermissionNotification` 重排 10s 通知。
- ✅ P2-16 Export reasoning 分支用 `removingSystemNoticeLines` 过滤 `💡` 系统提示行。
- ✅ P2-17 `MCPStatus.localizedLabel`（固定项 `NSLocalizedString`，unknown 原样），替换 `NSLocalizedString(动态label)`。
- ✅ P2-18 `StreamRenderText` 文件头注释如实说明 `split/liveTailText/displaySplit` 已无生产调用（保留 + 测试）。

**新增回归测试 4 条**：`testPartWithoutIDGetsStableDerivedID`、`testMalformedMessageFieldsDoNotFailWholeArray`、`testServerDateHandlesSecondsAndMilliseconds`、`testServerRulesDropConflictingDenyKeys`。

**如实说明**：P2-3 的 `serverDate` 用 1e12 作秒/毫秒分界（秒级时间最大约 3.1e10，毫秒级 2023 约 1.7e12），当前无边界误判风险；P0-2 重连仍用 `.distantPast` 播种（真实起点未知时的最保安择）。

## 八、结论

- 代码库工程素质高，**无必现崩溃、无数据损坏级缺陷**；本轮最值得动手的是 **P0-1（abortGeneration 泄漏）**、**P0-2（重连 run 起点残留 → 卡「生成中」/错误 flush）** 与 **P0-3/P0-4（流式性能双热点）**。
- 建议先做「方向 A + 方向 B 的清理收敛 + P1-1 一行崩溃防护」这一批，投入产出比最高；随后按方向 C/D 迭代。
- 现有测试全绿（439/439）是改造的安全网，每个修复都建议先补一条回归测试（尤其 P0-1/P0-2 这类状态泄漏，可用「遍历字典断言清理」的方式固化）。

## 九、第十一轮修复（2026-12-07）

`swift build` 零警告，`swift test --disable-sandbox --filter '.*'` **486/486 通过**（471 + 本轮新增 15 条回归）。

**权限规则**
- `SavedPermission.ruleKey/rules(from:)` 成为唯一解析源：跳过空 action 与 v2 字面量 `allow/deny`；非空但无可读工具名返回 `nil`，调用方保留本地规则。
- `ProviderStore.permissionRules` 改为薄封装；`SessionStore.syncSavedPermissionsFromServer` 与 `revokeServerAllowRules` 共用同一实现，消除三份映射逻辑漂移。
- 同步后同时镜像 `savedPermissionRules` 与 `deniedPermissionRules`；`.savedPermissionsDidChange` 观察者也刷新两个 published 镜像，设置页撤销 allow 后 deny 冲突不会残留。

**运行收尾**
- `session.idle` 与 `session.status == idle` 统一走 `finishRun(sessionID, resetRetryBudget: true)`：清理 run 起点、取消 2s 自动重试、重置重试预算与 retry 徽标。
- `finishRun` 默认不重置 `autoRetryCountBySession`，保持 `session.error → 一次自动重试` 的既有预算；只有成功 idle 路径重置。
- 纯状态 idle 不调用 `finishRun`，避免为从未运行的会话创建 `abortGenerationBySession` 键。

**Abort 并发**
- `pendingAbortRequests: Set` 改为 `[String: AbortRequestState]`（pending 计数 + 最新 sequence + 最新 abort 是否 clearQueue）。
- 只有最后一个在途 abort 完成才释放 `abortingSessionIDs` 并 flush；第一个完成的 `defer` 不再提前放行队列。
- `sendQueuedNow` 的后续决策抽成纯函数：最新且无在途请求 → 发送；最新但仍有旧 abort → 放回队首；非最新且后续是 Stop → 丢弃旧快照；非最新且后续仍是 SendNow → 放回队首；会话消失 → 最新则保留并提示。

**消失会话**
- `performSend` 增加 vanished 守卫，覆盖 Retry/Regenerate/SendNow/flushQueue/auto retry 等绕过 `send()` 的入口。
- `retryLastPrompt`/`regenerateLastResponse` 对 vanished 直接给出「会话已不可用、草稿已保留」错误，不再静默入队。
- `forgetVanishedSession` 补清 `lastSentPromptBySession`（避免附件 data URL 滞留）、`autoRetryCountBySession` 与 abort 请求状态；删除/重连路径同步清理。

**导出文件名**
- 新增 `TranscriptExporter.suggestedFilename(for:)`：清洗 `/ : \`、换行/控制字符，去掉重复 `.md`，按 UTF-8 字节截断到 200 字节，空标题回退本地化 `Session`；两个导出入口共用。

**仍留作下一轮**
- ~~`APIClient` 固定 30s 超时~~ 已在第十二轮按端点分级（`compact`/`summarize` 120s）。
- `EventStream` 仍在主队列解码大帧；迁移到串行后台队列需同步处理事件顺序与 generation。
- `SessionStore` 的 `draft`/`streamTick` 等高频 published 状态仍会让 `ChatView` body 重算；气泡 `Equatable` 已挡住行级重算，进一步需拆分 composer 状态。
- 可把删除/消失/重连的 per-session 清理收敛为 `purgeSessionState(_:)`，并加「删除后所有 per-session 字典为空」的遍历断言，防止后续新增字典再次漏清。

## 十、第十二轮修复（2026-12-07）

`swift build` 零警告，`swift test --disable-sandbox --filter '.*'` **489/489 通过**（第十一轮 486 + 本轮新增 3 条回归）。

- **端点级超时**：`APIClient.timeout(forPath:)` 按端点选择 30s/120s；`compact` 与 `summarize` 是模型重写整段转写的长任务，不再被统一 30s 超时误杀。
- **消失会话卡片**：`forgetVanishedSession` 撤下该会话的 pending permission/question 卡片，避免用户回答一个只能 404 的请求；`questionDrafts` 保留，会话恢复后重新拉取卡片时用户的选择仍在。

**仍留作下一轮**
- `EventStream` 大帧解码迁出主队列（需保持帧顺序与 generation 隔离）。
- `SessionStore` composer 高频状态拆分。
- `purgeSessionState(_:)` 清理收敛与遍历断言。

## 十一、第十三轮修复（2026-12-07）

`swift build` 零警告，`swift test --disable-sandbox --filter '.*'` **500/500 通过**（第十二轮 489 + 本轮新增 11 条回归）。

**SSE 解码移出主队列**
- `EventStream` 新增串行 `decodeQueue`（`.userInitiated`）：`ingest` 仍在主队列完成字节缓冲与帧边界扫描，`String` 转换、SSE 行拆分、`JSONSerialization`/`JSONDecoder` 全部移到后台队列。
- 新增 `generationLock` + `generationStorage`：`disconnect()` 与 `rejectResponse()` 先递增 generation，再清理任务/缓冲。后台解码块与主队列投递回调都校验 generation，重连后旧连接的排队帧不会污染新连接。
- 帧仍按到达顺序串行解码；`onEvent` 统一在 `DispatchQueue.main.async` 中投递，生产路径保持主线程回调与顺序不变。
- `decodeSynchronouslyForTesting` 保留同步路径给既有测试；`resetDecodeFailures()` 在同步测试模式下立即清零，避免 `disconnect()` 的异步清零与断言竞争。
- 新增 2 条回归：多帧异步解码顺序 + 主线程投递；`disconnect()` 后旧 generation 帧必须被丢弃。

**消失会话的压缩标记**
- `forgetVanishedSession` 补 `updateCompacting(false, for:)`：此前会话从服务端列表消失时 `compactingSessionIDs` 会保留该 id，选中会话可能永久显示「压缩中」并禁用 Compact 按钮。
- 新增 2 条回归：选中会话消失后 `isCompacting` 归零；后台会话消失只清自己的标记，不影响当前选中会话。

**Per-session 清理收敛**
- 删除与消失共用 `purgeRuntimeState(_:)`：轮询/加载任务、自动重试、abort 请求与 generation、retry/unread/inline error、状态与流活动时间、compacting、lastSentPrompt、autoTitleInFlight 一次清干净。
- 新增 `perSessionRuntimeKeysForTesting()` 枚举同一批集合；2 条遍历回归分别覆盖删除与消失，后续新增字典若忘记接入 purge 会直接失败。

**本地化 lint**
- 新增 `LocalizationLintTests`（4 条）：两个 strings 文件无重复 key、en key 全部被 zh-Hans 覆盖、zh-Hans 值不得等于 key（5 个专有名词/代码样例白名单）、key 与译文的格式符必须一致。

**导出文件名**
- 200 字节截断恰好落在 `.md` 后时会生成 `name.md.md`；截断后再剥一次扩展名，新增 1 条回归。

**仍留作下一轮**
- `SessionStore` composer 高频状态（`draft`/`streamTick`）拆分，进一步减少 `ChatView` body 重算。
- `EventStream` 显式 `shutdown()` 生命周期（当前主路径已由 `disconnect()` 断开 delegate 环引用）。
- 导出文件名其余边界可继续补（路径分隔符、换行、重复 `.md`、UTF-8 截断、截断后扩展名均已覆盖）。

## 十二、第十四轮修复（2026-12-07）

`swift build` 零警告，`swift test --disable-sandbox --filter '.*'` **505/505 通过**（第十三轮 500 + 本轮新增 5 条回归）。

**移除冗余发布**
- 删除 `@Published streamTick`：每次流式增量已经通过 `messages` 的 `@Published` 发布并递增 `transcriptRevision`，额外再发布一次 `streamTick` 会让 `ChatView` 在同一帧收到两次 `objectWillChange`。
- `ChatView` 的跟随滚动改用 `.onChange(of: store.transcriptRevision)`，新增消息与原地文本增长都能触发；`SessionListView` 注释同步更新。
- 新增 2 条回归：原地 delta 与新消息追加都必须推进 `transcriptRevision`。

**生命周期**
- `SessionStore.deinit` 显式 `eventStream.disconnect()`：URLSession 强引用 delegate，丢弃 store 时若不主动断开，socket 与 delegate 会互相持有；主线程直接断开，其他线程投递到主队列，避免与 delegate 回调并发。

**Abort 与问题卡**
- `performAbort` 清 pending question 时补记 tombstone（此前只有 permission 分支记）：刷新或重放的 `question.asked` 不会把用户刚停止的那一轮问题卡重新弹回。

**错误分类**
- 404 不再一律归为 `.modelUnavailable`：只有响应体确实提到 model/provider 时才提示换模型；会话/权限/问题不存在时新增 `.notFound`，提示「刷新后重试」，不再误导用户去换模型。

**图片缓存键**
- `ImageCache.cacheKey` 从「首 4KB + 尾 4KB + 长度」增加中段 4KB 窗口：同尺寸截图的 PNG 头与 IEND 尾通常相同，只看首尾会在同长度时碰撞并显示错误图片；仍保持 O(1) 主线程开销。

**仍留作下一轮**
- `draft` 仍由 `SessionStore` 直接发布，每次键入会让 `ChatView.body` 重算；拆分 composer 状态仍是下一项结构性优化。
- `EventStream` 已有显式 `disconnect()` 与 `SessionStore.deinit` 兜底，可评估是否再暴露独立 `shutdown()` 名称。

## 十三、第十五轮优化（2026-12-07）

`swift build` 零警告，`swift test --disable-sandbox --filter '.*'` **507/507 通过**（第十四轮 505 + 本轮新增 2 条）。

**可观测性**
- `Log.swift` 新增 `Performance.signposter`（subsystem `com.local.deveco-codesktop`，category `performance`）。
- 埋点：`App.started`、`Composer.ready`、`ChatView.body`、`TranscriptRows.rows`、`StreamingReveal.update`、`StreamingReveal.firstText`、`SSE.frame.decoded`、`SSE.frame.handled`、`Transcript.deltaFlushed`。
- 10 次启动到 `Composer.ready`：拆 draft 前 p50 308.7 / p75 320.2 / p95 548.1ms，拆后 p50 305.0 / p75 312.2 / p95 503.7ms；两轮首发均为安装后冷启动，其余 9 发稳定在 256–329ms。结论是没有可测回退，不能宣称提速。

**拆分 draft**
- 新增 `ComposerModel` 持有 draft；`SessionStore.draft` 改为计算属性透传，`draftsBySession` 与 400ms debounce 不变。
- `ChatView` 不再在 body 读取 draft：`ComposerInput`、`ComposerPalette`、`ComposerSendButton` 各自观察 composer；`inputHeight` 下沉到 `ComposerInput`，避免文本高度回写父级 `@State`。
- 补全面板模型用 `@State` 持有引用而非 `@StateObject`：后者会让模型每次发布反向失效 `ChatView`，实测会把 12 次按键放大成 12 次 body 重算。
- `ComposerIsolationTests` 钉住：键入时 `SessionStore.objectWillChange` 发布 0 次，`ComposerModel` 发布 1 次；用户输入不推进 `draftToken`。

**菜单栏**
- `MenuBarIcon` 改为 `terminal` SF Symbol + `isTemplate = true`，跟随系统明暗与强调色；不再使用 18pt 彩色 squircle。

**仍留作下一轮**
- 逐键/流式/切换会话的 GUI A/B/A/B 配对；本轮只完成启动项。
- `file.edited` / `workspace.status` 消费、内存压力清缓存、View 层组合测试、分发公证与多窗口定位。
