# dsh-chime 架构契约（所有 teammate 必读）

> 本文件是唯一事实来源。所有接口先在这里定死，再各自实现。
> 证据文件在 `.probe/`（从 DSH `app.asar` 提取的真实源码），引用格式 `文件:行号`。

---

## 0. 产品目标

DSH 音效插件。四类事件各一个音效，**默认全部为空 → 不响**：

| key | 事件 | 含义 |
|---|---|---|
| `approval` | 权限审批 | 等待用户批准工具调用 |
| `question` | 回答问题 | `ask_user_question` / 计划审批 |
| `interrupted` | 中断 | 对话因错误无法继续 |
| `completed` | 完成 | 任务真正结束 |

硬性要求：
1. **链接式**：用户自己提供音频（http(s) URL 或本地绝对路径），插件**不复制**文件到插件目录。
2. **每个音效独立音量**。
3. **多会话开关**：可关掉"背景会话也响"。
4. **自动重试不响**：会被自动重试的失败不得触发 `interrupted`。
5. **配置页写在 DSH 插件页里**，不新增顶层设置页。
6. 静态插件包。

---

## 1. 形态与构建

**以 client 为主，host half 只做本地路由**：功能主体在 client half；host half 提供三条 loopback 路由
（`/dsh-chime/asset`、`/dsh-chime/list`、实验性的 `/dsh-chime/raise`，见 §4.8）。原因：音频字节与窗口唤起
都需要 Node 侧能力，而所需 Remote 通道并不都存在（`directory-picker/unavailable` 等，见 §2.1），自建
`@Remote` 需要 Typert 代码生成（`typert.host.js` / `typert.remote-client.js`），不划算。

**client bundle 格式**（DSH 的 `window.__ModuleLoader__.load` 协议，证据 `.probe/ui-session-client.js:1-4`、`.probe/client-modules-README.md:48`）：

```js
window.__ModuleLoader__.load({
  id: "dsh-chime",
  factory: (require) => {
    var module = { exports: {} };
    var exports = module.exports;
    // ... bundle 内容，可用 require("@deepseek-ai/cordis") 等
    exports.apply = apply;
    exports.inject = inject;
    return module.exports;
  }
});
```

构建用 **esbuild**：`format: 'cjs'` + `external` 保留 `require(...)`，再套上面的 wrapper（esbuild 的 cjs 输出正好用 `module.exports` / `require`）。
`package.json` 必须是：`exports["./client"] -> ./lib/client.js`，`dsh.client = { platform: "web", inject: [...], external: [...] }`（证据 `asar:/dsh/node_modules/@deepseek-ai/dsh-client-ui-jobs/package.json`）。

**构建器只提供已构建的 bundle** —— `lib/client.js` 必须先构建出来（证据 `.probe/client-modules-README.md:48-50`）。

---

## 2. 已核实的 DSH API

### 2.1 client half 可用能力

| 能力 | 调用 | 证据 |
|---|---|---|
| 取服务 | `ctx.get(name)` | Builtin provider |
| 生命周期 | `ctx.effect(fn, label)` | 同上 |
| 注册 UI | `ctx.slots.inject(slot, () => ctx.slots.register({...}, Component))` | `.probe/plugin-manager-README.zh.md:62-82` |
| 读本地文件字节 | `ctx.remote.workspaceFiles.readBytes(sessionId, path, options, signal)` | `.probe/workspace-files-client.js:110,363` |
| 浏览选目录 | `ctx.remote.directoryPicker.pick(signal)` → `string \| null` | host Service catalog |
| 列目录 | `ctx.remote.directoryPicker.list(path, signal)` | 同上 |
| 后台任务流 | `ctx.remote.job.list({ sessionId }, signal)` → `JobListFrame{type:'rows', jobs: JobView[]}`（**无自然结束**） | host Service catalog |

> ⚠️ `readBytes` 的 client 侧调用**传 sessionId，不传 `{sessionId, workspaceRoot}`**（wire 层做 lookup，证据 `.probe/workspace-files-client.js:110,363`）。返回 `WorkspaceFileBytes{ data: Uint8Array, offset, eof, absolutePath, version, bytes }`。

### 2.2 会话状态源（核心）

`ctx.uiSession.sessionStatus` 是会话状态表。**DSH 0.2.3 起它是需要注入的独立子服务**：客户端 `inject` 里要有 `'uiSession.sessionStatus'`，否则读该属性直接抛 `cannot get property ... without inject`。`getSnapshot()` / `subscribe()` 给出 `Map<SessionId, SessionStatus>`（证据：`dsh-client-ui-session-status` 的 `README.zh.md` 与 `src/client/status.ts`）：

```ts
type SessionStatus = {
  running: boolean | undefined;
  pendingInteraction: PendingInteraction | undefined;
  /** 宿主阅读记录：这一轮完成且用户还没看过（可见且聚焦地打开该会话时不计）。 */
  completionUnread: boolean;
  /** 未读，且最近一个完成的轮次以宿主观察到的执行错误结束。 */
  completionFailed: boolean;
};
```

服务上另有两个成员：`readingReady`（前端是否已取得宿主阅读基线；LiveShare 只读视图下恒为 false）与 `mark(sessionId, unread)`（标为已读/未读；基线未就绪时拒绝）。**基线没就绪时 `completionUnread` / `completionFailed` 恒为 false**，插件据此退回纯本地判定（§3.5）。

在 **slot 组件**里用 standard prop `useSessionStatus(selector)` 更规范（证据 `settings.section` catalog 的 `standardProps`）。

`pendingInteraction` 的 `kind` ∈ `'approval' | 'plan-review' | 'question'`（证据 `.probe/workspace-client.js:441-448`）。

### 2.3 会话列表

`ctx.get('sessions').list` 是 `ObservableSnapshot<SessionListSnapshot>`：
- `ids: SessionId[]`
- `byId: Record<SessionId, { running, retainedBy: { mainView?: number }, ... }>`
- `projectionsBySession[id].values.subagentCatalog` → 子代理数组，每项 `{ id, ... }`
- `phase: 'pending' | 'ready'`

子代理计数参考实现（证据 `.probe/workspace-client.js:449-451`）：

```js
runningChildCount(list, parentId, statuses) {
  return list.projectionsBySession[parentId]?.values.subagentCatalog?.reduce(
    (count, child) => count + ((statuses.get(child.id)?.running ?? list.byId[child.id]?.running) === true ? 1 : 0), 0) ?? 0;
}
```

`retainedBy.mainView > 0` = **当前激活的会话**（证据 `.probe/ui-session-client.js:283,339-341`）。

### 2.4 配置页落点

DSH 的原则是「自带配置的插件把配置渲染在本页而不是设置里」（证据 `.probe/plugin-manager-README.zh.md:60`）。

**主落点：`plugins.row.config`**（keyed slot）。本插件是**自引用 bundle**（见 §6），patch 声明的行 id 为 `chime`，
于是插件详情页的该行出现「配置」控件，点开即我们的表单：

```jsx
ctx.slots.inject('plugins.row.config', () => ctx.slots.register({
  name: 'plugins.row.config',
  key: 'dsh-chime#chime',        // <包名>#<行 id>
  locale: 'dshChime',
}, ({ t, view }) => view === 'summary' ? <ChimeSummary t={t} /> : <ChimeSettings t={t} />))
```

**兜底：`plugins.item`**（list slot，root scope）—— 出现在插件页「官方」分组，点开同样是完整配置页：

```jsx
ctx.slots.inject('plugins.item', () => ctx.slots.register({
  name: 'plugins.item',
  id: 'dsh-chime',
  order: 100,
  label: '提示音',
  locale: 'dshChime',
}, ({ t, view }) => view === 'summary' ? <ChimeSummary t={t} /> : <ChimeSettings t={t} />))
```

`view: 'page'` 渲染完整表单，`view: 'summary'` 渲染卡片摘要。两者由 **Lead 在 `index.js` 里二选一或同时注册**，
UI 组件本身与注册方式无关。

可选增强：`plugins.detail.section` 追加区块，`subject` 为 `{kind:'bundle'|'row'|'item', ...}`（证据 `.probe/plugin-manager-README.zh.md:74-82`）。

### 2.5 音频播放

**必须走 Web Audio**（`AudioContext` + `decodeAudioData` + `BufferSource` + `GainNode`），
不能把 `HTMLAudioElement` 当主引擎：

> 浏览器的 autoplay 策略要求 `HTMLMediaElement.play()` 落在用户手势的有效期内
> （transient activation）。而本插件的**核心场景恰恰是自动触发**——对话完成、审批、
> 中断，那时没有任何手势，`play()` 必然抛 `NotAllowedError`。

`AudioContext` 只需要在**任意一次**用户手势里 `resume()` 一次
（本插件在首次 `pointerdown` / `keydown` 时解锁，见 `src/client/index.js` 的
`dsh-chime: audio unlock` effect），此后 `BufferSource.start()` 不再受 autoplay 限制。

- 本地文件：`workspaceFiles.readBytes` → `arrayBuffer` → `decodeAudioData`
- URL：`fetch` → `decodeAudioData`（需目标站 CORS）；失败回退 `HTMLAudioElement`
- 音量：每个音效一个 `GainNode`，天然独立
- `preview` 失败时抛带原因的 `Error`（供设置页显示）；`play` 静默返回 boolean，
  另有 `lastFailure(kind)` 供诊断

---

## 3. 四类事件判定规则（**核心，防误报**）

> 背景：DSH 的 `agent/status` **只看 agent loop 的 phase**，与后台 job 零交互
> （证据 `.probe/agent-loop.js:790-798` + `.probe/api-list.js:93`）。所以 `running === false` **不等于**任务结束。

### 3.1 优先级

同一会话同一时刻只响一个音。优先级（高 → 低）：`approval` > `question` > `interrupted` > `completed`。
同一 tick 内多类事件同时成立时，只取优先级最高的一个。

### 3.2 `approval`（权限审批）

```
status.pendingInteraction?.kind === 'approval'
```
上升沿触发（undefined/其他 → 'approval'）。消失时重置。

### 3.3 `question`（回答问题）

```
status.pendingInteraction?.kind === 'question' || === 'plan-review'
```
上升沿触发。`plan-review` 归入 `question`。

### 3.4 `interrupted`（中断）—— **必须排除自动重试**

判定源（择一，实现时优先用能确认终局的）：

- **首选**：`SessionSnapshot.lastAgentError` 从 falsy → truthy 的**上升沿**。
  它是 agent 级的最终错误，重试成功不会留下它。
- 兜底：session 事件流里 `turn/end` 且 `data.reason.kind === 'error'`。
- **禁止**使用 host 的 `agent/request-error`（它包含会被自动重试的失败，违反需求 4）。

`SessionSnapshot` 由 `ctx.get('sessions').retain(id)` → `binding.session.getSnapshot()` 获得，字段含 `lastAgentError: string|null`、`promptError`、`running`。
仅在 `running === false` 后仍存在 `lastAgentError` 上升沿时才响（避免重试期间的瞬时错误）。

### 3.5 `completed`（完成）—— **必须复合判定**

```
真完成 = running === false
      && runningChildCount(list, sessionId, statuses) === 0     // 无在跑子代理
      && activeJobCount(sessionId) === 0                        // 无在跑后台 job
```

- `activeJobCount`：`ctx.remote.job.list({sessionId})` 流的最新帧里 `status ∈ {'running','stopping'}` 的条数。
- 从 `running === true` 开始跟踪，只有**观察到过 running（或 job 活跃）之后再落到全空闲**，才算一次完成 —— 防止初始状态误触发。
- 需要一个**防抖窗口**（建议 1200ms）：窗口内若 `running` 回到 true 或出现新 job，则取消本次完成。
- **宿主阅读记录优先（0.2.3+）**：`readingReady === true` 时，`completionUnread === false` 且事件来自非当前会话 → 说明这一轮用户已经在别处读过，不再补响；`completionFailed === true` → 发 `interrupted` 的失败音而不是完成音，且同一回合已经由错误沿响过时不再补一声。基线未就绪（旧宿主、LiveShare）退回上面的本地判定。

### 3.6 多会话

- `sessionId` 是否为「当前激活会话」：`sessions.list.byId[id].retainedBy.mainView > 0`。
- 这个维度只是提醒判定的一半，另一半是窗口焦点 —— 见 §3.7。

### 3.7 提醒时机（音效与通知共用的一套判定）

> 依据：Codex 桌面端通知系统的调研。Codex 只判断「窗口是否聚焦」，而它自己的 Issue 也承认
> 漏掉了「事件来自哪条对话」；本插件两个维度都判。

提醒的送达由**两个维度**决定，音效与通知**各选一档**，但**共用同一份判定**：

| 维度 | 来源 |
|---|---|
| 事件是否来自当前会话 | `sessions.list.byId[id].retainedBy.mainView > 0` |
| 窗口此刻是否拥有焦点 | `document.hasFocus()`（`presence.js`；被其他窗口遮挡时它同样为 false） |

五档策略（`ATTENTION_POLICIES`）：

| 策略 | 当前会话·聚焦 | 当前会话·失焦 | 其他会话·聚焦 | 其他会话·失焦 |
|---|---|---|---|---|
| `current-only` | 送达 | 送达 | — | — |
| `away` | — | 送达 | — | 送达 |
| `away-or-other` | — | 送达 | 送达 | 送达 |
| `always` | 一律送达 | | | |
| `never` | 一律不送 | | | |

要求：

- 判定实现在 `detect.js` 导出的纯函数 `shouldDeliver(policy, isActiveSession, focused)`，可直接单测；
  未知取值一律按历史默认 `current-only` 处理，配置损坏时行为仍可预期。
- **任何一步读不到都按「在场」处理**（`document` 不可用、`hasFocus()` 抛错、依赖缺失）：
  宁可多提醒一次，绝不因为读不到焦点而静默。
- `completionMinSeconds` 与 `maxDepth` 两道既有门槛依旧独立生效，且对两条通道一视同仁。
- 音效与通知共用同一个函数、同一份在场感是**刻意的**：Codex 桌面端出过「系统通知关了声、
  提示音照响」的错位，共用判定就不会有这个问题。
- 宿主阅读记录（`completionUnread` / `completionFailed` / `readingReady` / `mark`）是 0.2.3 起判定「完成、失败、有没有读过」的真值来源：本地「活跃过 + 防抖」只负责时机。**旧结论（`completionUnread` 只对非主会话置位、主会话恒为 false）在 0.2.3 已不成立**——现在它与阅读记录一致，只在该会话可见且聚焦地打开时不置位。点掉一条完成类通知时插件调用 `mark(id, false)` 把这一轮标为已读（桌面没能把窗口拉到前台时，宿主的自动确认不会发生）。

---

## 4. 模块接口（先定死，各自实现）

所有模块都是 **ESM**，位于 `src/client/`，由 esbuild 打包进单文件 `lib/client.js`。

### 4.1 `config.js`（owner: audio-and-config）

```js
/** 音效种类（顺序即 UI 顺序） */
export const CHIME_KINDS = ['approval', 'question', 'interrupted', 'completed'];

/** 单个音效配置；src 为空字符串表示未配置（不响） */
export const DEFAULT_CHIME = { src: '', volume: 0.8, source: 'url' };
// source: 'url' | 'file'

export const DEFAULT_CONFIG = {
  attention: {                    // 提醒时机：会话维度 × 窗口焦点维度（§3.7）
    sound: 'current-only',        // 音效：只看当前会话（历史行为）
    notify: 'away-or-other',      // 通知：我不在、或事情在别的会话
  },
  completionMinSeconds: 10,       // 「完成」的最短任务时长（秒）；0 = 总是响
  enabled: true,                  // 音效总开关
  maxDepth: 0,                    // 最深发声的会话层级；0 = 只有主对话
  notify: {                       // 系统通知：独立于音效的第二条通道（§4.7）
    enabled: false,               // 通知总开关
    kinds: { approval: true, question: true, interrupted: true, completed: true },
    raiseWindow: false,           // 实验性：点击通知时让 Desktop 外壳把窗口带到前台
  },
  kinds: {
    approval:    { src: '', volume: 0.8, source: 'url' },
    question:    { src: '', volume: 0.8, source: 'url' },
    interrupted: { src: '', volume: 0.8, source: 'url' },
    completed:   { src: '', volume: 0.8, source: 'url' },
  },
};

/** ObservableSnapshot<Config> 风格 */
export function createConfigStore() {
  return {
    getSnapshot(),              // () => Config
    subscribe(fn),              // () => unsubscribe
    update(patch),              // 浅合并顶层
    setKind(kind, patch),       // 合并某个音效
    reset(),
  };
}
export function normalizeConfig(raw); // 容错读入（旧版本/损坏数据）
```

持久化：`localStorage`，key `dsh.chime.config.v1`。
> DSH 自己就用 localStorage 存浏览器侧偏好（证据 `.probe/plugin-manager-README.zh.md:153`）。

### 4.2 `audio.js`（owner: audio-and-config）

```js
/**
 * @param {object} deps
 * @param {(path:string, signal:AbortSignal)=>Promise<{data:Uint8Array, version:string}>} deps.readLocalFile
 * @param {(path:string)=>boolean} deps.isLocalPath
 */
export function createAudioEngine(deps) {
  return {
    /** 预解析并缓存（URL 直连；本地路径走 readLocalFile → Blob URL） */
    async prepare(kind, src, source),
    /** 播放；src 为空直接 resolve(false) 不发声 */
    async play(kind, { src, source, volume }),
    /** 仅设音量，0..1，钳制 */
    setVolume(kind, volume),
    /** 试听（等价 play，但忽略未配置则返回 false） */
    async preview(kind, { src, source, volume }),
    dispose(),
  };
}
```

要求：
- 本地路径：`readLocalFile` → `new Blob([data])` → `URL.createObjectURL` → `Audio`；**按 `version` 做缓存**，版本没变不重复读。
- 播放失败（`NotAllowedError` autoplay 拦截、404、解码失败）**必须静默 catch**，不得抛到调用方。
- 同一 kind 连续触发要能打断上一次（`currentTime = 0` 或新建实例）。

### 4.3 `assets.js`（owner: host-and-assets）

```js
/** 判断是否为本地绝对路径（Windows 盘符 / UNC / POSIX 绝对路径），而非 http(s) URL */
export function isLocalPath(src);

/** 构造读取器：client 侧调 workspaceFiles Remote */
export function createLocalFileReader(ctx) {
  return {
    /** 读任意本地文件字节；自动选一个可用 sessionId */
    async read(path, signal),      // → { data: Uint8Array, version: string }
  };
}

/** 目录浏览数据源，供配置页的文件选择器用 */
export function createFileBrowser(ctx) {
  return {
    /** 原生选目录对话框 → 绝对路径 | null */
    async pickDirectory(signal),
    /** 列出目录下的音频文件 */
    async listAudioFiles(path, signal),   // → [{ name, path, size }]
  };
}

export const AUDIO_EXTENSIONS = ['.mp3', '.wav', '.ogg', '.m4a', '.aac', '.flac', '.webm'];
```

实现要点：
- `read`：`ctx.remote.workspaceFiles.readBytes(sessionId, path, {}, signal)`。`sessionId` 取 `ctx.get('sessions').list.getSnapshot().ids[0]`（或当前激活会话）。失败时给出可读错误。
- `pickDirectory`：`ctx.remote.directoryPicker.pick(signal)`；不可用时返回 null。
- `listAudioFiles`：`ctx.remote.directoryPicker.list(path, signal)` 过滤 `AUDIO_EXTENSIONS`。

### 4.4 `detect.js`（owner: detector）

```js
/**
 * @param {object} deps
 * @param {() => Map<SessionId, SessionStatus>} deps.getStatuses
 * @param {() => SessionListSnapshot}            deps.getSessionList
 * @param {(sessionId) => Promise<number>}       deps.countActiveJobs
 * @param {(event: {kind, sessionId, urgent?: boolean}) => void} deps.onChime
 * @param {() => Config}                         deps.getConfig
 */
export function createDetector(deps) {
  return {
    /** 开始监听（轮询兜底）；返回 dispose */
    start(),
    /** 事件驱动：数据源变化时请求一次立即求值；tick 进行中只合并为一次补跑 */
    poke(),
    /** 单次求值（测试用，可注入假数据） */
    evaluate(statuses, list, activeJobs),
    dispose(),
  };
}
```

要求：
- 内部维护 per-session 的上一次状态快照，只做**上升沿**触发。
- 实现 §3 全部规则，特别是 §3.5 的复合判定与防抖、§3.4 的重试排除。
- **`evaluate(...)` 必须是纯函数式的单步求值**，便于单测（用假数据直接跑）。
- **`poke()` 必须绕开定时器**：`index.js` 订阅 `uiSession.sessionStatus` / `sessions.list` 后调用它，后台标签页（定时器被浏览器节流甚至冻结）也要能即时发声。tick 进行中重复调用只合并成一次补跑；`dispose()` 之后是空操作。
- 轮询（`start()` 的 `pollMs`）只作**兜底**，不得成为唯一的求值路径。
- 事件带 `sound: boolean` 与 `notify: boolean`，分别是两条通道的结论（判定见 §3.7）：
  `true` = 按该通道自己的策略，这条应当送达。音效看 `enabled` + 音源，通知看 `notify.enabled` +
  `notify.kinds[kind]`；两条通道都不需要时，这条事件根本不产出。

### 4.5 `settings.jsx`（owner: settings-ui）

```jsx
export function ChimeSettings(props); // slot 组件，view 由 index.js 决定
export function ChimeSummary(props);  // 卡片摘要（view === 'summary'）
```

UI 内容。**卡片顺序即优先级：通道 → 通用规则 → 事件**：

1. **音效**：总开关 + 音效提醒时机（§3.7 的五档下拉）
2. **系统通知**：总开关 + 通知提醒时机（同一个下拉）+ 权限三态与「授权」按钮
3. **通用配置**：最深响应的对话层级 + 最短任务时长 —— 两条通道共用的安静规则（§3.7）
4. **每一类事件一张卡片**（权限审批 / 回答问题 / 中断 / 完成）：
   标签与说明 + 音源输入框（URL 或绝对路径）+ 音量滑块（0-100）+「试听」/「清除」
   + 「也发系统通知」勾选（写 `notify.kinds[kind]`）+ 该类专属的「测试通知」按钮

- 未配置音源时输入框为空、显示「未设置（不响）」，「试听」/「清除」随之禁用。
- 通知总开关未打开时，事件卡片上的勾选**仍可配置**，只是旁边提示「暂时不生效」——
  配置与启用是两件事，不因为它没开就禁止用户先配好。
- 保存：直接写入 config store（live 生效，不需要独立「保存」按钮）。

依赖注入：组件通过 props 接收 `{ t, configStore, audioEngine, notifier, fileBrowser }`，**不要直接 import**（便于测试与解耦）。

### 4.6 `index.js`（owner: **Lead**）

组装全部模块、注册 slot、启动 detector。**由 Lead 独占，其他人不要改。**

### 4.7 `notify.js`（owner: notify）

```js
/**
 * @param {object} [deps]
 * @param {() => Config} [deps.getConfig]                    读 `notify.enabled` / `notify.kinds`
 * @param {typeof Notification} [deps.NotificationCtor]      可注入（默认全局 `Notification`），便于单测
 * @param {(event) => {title: string, body?: string}} [deps.buildMessage] 本地化文案
 * @param {(event: { kind: string, sessionId?: string }) => void} [deps.onClick]
 *   点击通知的回调（把窗口拉到前台并打开对应会话）
 */
export function createNotifier(deps) {
  return {
    supported(),            // () => boolean
    permission(),           // () => 'unsupported' | 'default' | 'granted' | 'denied'
    requestPermission(),    // () => Promise<同三态>，**必须在用户手势里调用**
    explain(event),         // (ChimeEvent) => { ok, reason }，**只预检不弹**：报告卡在哪一步
    notify(event),          // (ChimeEvent) => boolean，是否真的弹出
    dispose(),
  };
}
```

要求：

- **只认 `config` 里的 notify 那一份**：总开关 `enabled`、逐类 `kinds[kind]`，再加上它自己的
  提醒时机 `attention.notify`（§3.7）。音效总开关关着、音源留空都不影响通知 —— 两条通道互不牵连。
- 判定顺序：总开关 → 逐类开关 → 环境支持 → 权限已授予 → 构造成功；
  **任何一步失败都只返回 `false`，绝不抛错**。
- 每条通知固定 `silent: true`：声音归音效通道管，避免系统提示音与自定义音效叠成「双响」。
- `tag` 形如 `dsh-chime:<kind>:<会话 id>`，**总长必须 ≤ 48 字符**（id 过长时只保留尾部）：
  同一会话的同类事件互相替换，不在通知中心堆成一串。⚠️ 这条上限不是随手定的 —— **Windows
  toast 的 `Tag` 属性封顶 64 字符，超长会被 Chromium 整条静默丢弃**（构造函数照样成功、
  `error` 事件都不发、既不弹横幅也不进通知中心）。DSH 的 `session-<uuid>` 拼上前缀正好 64
  字符，这是实测踩出来的坑，`test/notify.test.mjs` 有回归用例钉住。
- 点击时关闭自己并回调 `onClick(event)`（`index.js` 依次做三件事：`window.focus()` 兜底、
  `ctx.uiWorkspace.openSession(sessionId)` 把主区域切回该会话、以及按实验性字段
  `notify.raiseWindow` 发一条 `POST /dsh-chime/raise` 让 Desktop 外壳把窗口带到前台）。
  跳转只对会话列表里存在的 id 执行；服务缺失或目标已归档时降级为仅聚焦，绝不因跳转失败抛错。
- `notify.raiseWindow` **默认关闭、标注为实验性**：页面聚焦不能保证原生窗口激活，开启后由
  host 半请求 Desktop 恢复并聚焦（§4.8）。Windows 校验实际前台窗口；macOS / Linux 走
  `dsh://open`。并发点击共享一次辅助进程执行，只对 Desktop 安装生效，Web 安装直接跳过。
- 环境不支持（`Notification` 不存在，例如 Node 侧）时 `supported() === false`、`notify()` 恒 `false`。
- `explain(event)` 走与 `notify()` **完全相同**的判定链，但**不真的弹**，只返回原因码：
  `ready` / `disabled` / `kind-off` / `unsupported` / `permission-<state>` / `config-error` /
  `unknown-kind` / `disposed`。设置页的「测试通知」按钮用它把「点了没反应」变成一句明确的原因；
  `test/notify.test.mjs` 有一条用例专门钉住「两者结论永远一致」。

---

### 4.8 `host/index.js`（owner: host-and-assets）

三条 loopback 路由（`webServer.register({ kind: 'prefix', ... })`）：

| 路由 | 方法 | 作用 |
|---|---|---|
| `/dsh-chime/asset?path=<绝对路径>` | GET / HEAD | 音频字节（Content-Type、`no-store`、单段 Range → 206） |
| `/dsh-chime/list?path=<绝对目录>` | GET / HEAD | `{ path, entries, truncated }`，只列目录与音频白名单文件 |
| `/dsh-chime/raise` | POST | 实验性：请求 Desktop 外壳把窗口带到前台 |

`raise` 的两道限制（实现见 `createRaiseHandler`）：

- 只接受 `POST`，且必须带 `x-dsh-chime: raise` 头。跨站请求带自定义头会触发 CORS 预检，
  预检不通过时浏览器不会真正发出请求 —— 避免任意网页把 DSH 窗口弹到前台。
- Windows 使用 PowerShell（`-EncodedCommand`，UTF-16LE），按宿主父进程 PID 精确选择 Desktop
  主窗口；无目标或存在多个候选时不猜测。最小化窗口通过 `SC_RESTORE` 恢复；隐藏窗口只由
  Desktop 的单实例 `dsh://open` 路径显示，不直接调用 Win32 `ShowWindow`。启动副实例前清除
  子进程环境中的 `ELECTRON_RUN_AS_NODE` 等 Node 模式变量，不停止或重启现有实例。
- Windows 激活先调用普通前台 API；**正常可见窗口拿不到前台时紧接着做一次最小化-恢复**
  （前台锁生效时只有系统恢复命令能让窗口自己重新拿到前台），恢复后还会补一次普通前台
  API，可能看到一次闪动。之后才通过 Desktop 请求恢复/显示并做有限重试；**隐藏（关闭到托盘）
  的窗口只重试普通前台 API，绝不走最小化-恢复** —— 那会把刚显示并置顶的窗口压到最底层、
  看起来像失焦。全程不注入 Alt、不附加输入线程、不修改
  系统前台锁。诊断字段 `restoreCycle` 标明是否走过最小化-恢复，`restoreOutcome` 标明窗口
  是否真的最小化过（`minimize-timeout` 说明系统没执行这条命令）。新输入切换到其他前台窗口
  后取消重试；单纯鼠标移动不会取消。系统仍可能拒绝激活。
- `execFile` 等待辅助进程结束，超时为 8 秒；并发请求合并，完成或失败后均允许下一次执行。
  `requested` 仅表示命令执行成功，Windows 的 `activated` 才表示已核对前台 HWND；`reason`
  区分未找到、候选歧义、隐藏、还原未完成、前台拒绝、输入打断及辅助进程错误。脚本将
  结构化结果追加到临时目录的诊断日志，客户端保留失败诊断但不阻塞通知关闭。
- macOS 使用 `open dsh://open`，Linux 使用 `xdg-open dsh://open`，不据退出码宣称真实聚焦；
  未知平台返回 `{ requested: false }`。命令失败转为响应结果，不向宿主路由外抛异常。

---

## 5. 协作纪律

- **写文件范围严格按 owner 划分**，不要碰别人的文件。
- 只用 ESM；不要引入除 `react` 以外的新运行时依赖。
- 所有对外函数都要有 JSDoc 注释（DSH 风格）。
- 不做未在本文档定义的重构。

---

## 6. 打包形态（自引用 bundle）

单包 `dsh-chime`，同时声明 bundle 与 client：

```jsonc
// package.json
"dsh": {
  "bundle": { "patch": "./cordis.patch.yml" },
  "client": { "platform": "web", "inject": [], "external": [] }
}
```

```yaml
# cordis.patch.yml  —— 声明插件行，行 id 为 chime
- insert:
    - id: chime
      name: 'dsh-chime'
```

```
dsh-chime/
├── package.json
├── cordis.patch.yml          Loader 行声明
├── icon.svg
├── build.mjs                 esbuild 构建
├── src/
│   ├── host/index.js         Loader 行占位（apply 为空）
│   └── client/               ← 全部功能
│       ├── index.js          Lead 独占：组装 + 注册 slot
│       ├── config.js         owner: audio-and-config
│       ├── audio.js          owner: audio-and-config
│       ├── assets.js         owner: host-and-assets
│       ├── detect.js         owner: detector
│       └── settings.jsx      owner: settings-ui
└── lib/
    ├── index.js              构建产物
    └── client.js             构建产物（__ModuleLoader__ 协议）
```

构建命令：`node build.mjs`（需先 `pnpm add -D esbuild`）。

## 7. 可选经验球组件

本节覆盖 §6 原先的单组件打包说明；原通知行为不变。

- Loader 行：`chime-xp`，具名入口 `dsh-chime-xp`，默认 disabled。子包通过主包的工作区依赖及 `bundledDependencies` 分发；不需要单独发布，不引入第三方运行时依赖。开发环境须建立该工作区依赖链接，打包须实际携带其 `node_modules` 内容。
- 展示元信息：子包导出 `./locale/*.json`，中英 `meta.title` 分别为“经验球音效”和“Experience orb chimes”。行 ID、客户端模块 ID、配置槽位和 localStorage 键与旧路径入口保持一致。
- 宿主仅注册自身的 `/dsh-chime-xp/asset` 与 `/dsh-chime-xp/list`，复用原请求处理器。不依赖通知 fiber，也不注册窗口唤起路由。
- 浏览器使用 `src/xp/index.js` 组装，仅在 `plugins.row.config` 的 `dsh-chime#chime-xp` 注册配置 UI。原 bundle 配置 UI 不添加经验球控件。
- 配置键为 `dsh.chime.xp.config.v1`，独立 store；字段与范围见 `docs/xp-orbs.md`。自动播放默认关闭，音源默认空，音量默认 0.1，时长默认 1–3 秒，频率默认 6 个/秒。
- 从当前会话借用 binding.eventSource，仅读取新增 append 中的 `tool/result`，不按工具名称筛选；初始历史、replace、prepend、已处理 seq 不触发。会话切换释放旧订阅，不额外 retain。
- 同时仅一个连响计时器，重入取 max(end, now + sampleDuration)，不按次数累加；每秒最多 10 声，不补播定时器错过的机会。
- 每声 pitch = 0.9 + (r1-r2)*0.35，通过 playbackRate 同步变速变调。允许自然尾音重叠，全引擎最多 32 个声部；原引擎默认 allowOverlap=false，原通知同类打断行为不变。
- 配置关闭/音源改变、失焦或隐藏（除非允许后台）、等待交互、Agent 空闲、会话切换与组件卸载均取消调度和在途播放，不影响其他组件。
- 所有监听、计时器、音频节点和订阅随组件释放。单声试听和节奏试听仍使用自选音源，不内置或下载 MC 文件。
- 构建生成 `lib/{index,client}.js` 和 `components/xp/lib/{index,client}.js`。最低宿主版本为 0.2.1-rc.2。

## 8. 分支与版本

- `main` 维护正式通知功能；`playground` 长期维护可选整活功能，不默认向 `main` 合并。
- `main` 版本为 `M.m.p` 时，`playground` 使用同一个 `M.m.p` 加两段预发布后缀 `-playground.<迭代>.<重发>`：前缀与 `main` 完全一致。
- `<迭代>` 每次本分支自身更新递增，`<重发>` 是同一迭代内的重发号（首次为 0）；基线随 `main` 移动时两段都从起点重新开始，主线版本变化本身不算一次本分支迭代。
- 例如 `main` 为 `0.7.0` 时，`playground` 为 `0.7.0-playground.1.0`；本分支再次独立更新后为 `0.7.0-playground.2.0`，`main` 仍为 `0.7.0`。
- 主包与经验球子包使用完全相同的版本号。版本字符串采用 SemVer 的预发布格式（两段都是无前导零的数值标识符）；分段计数属于本项目的分支约定。对外发布使用独立 `playground` 渠道，不覆盖正式渠道 `latest`。
