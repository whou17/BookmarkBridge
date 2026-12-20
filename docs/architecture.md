# BookmarkBridge 工程施工方案

> **适用对象**：本方案可直接作为项目初始化上下文提交给 AI 编程助手（如 Antigravity），按 Phase 1 ~ Phase 4 分阶段推进开发与验收。

---

## 1. 项目概览与核心架构

* **项目名称**：`BookmarkBridge`
* **核心目标**：在 macOS 上通过「原生菜单栏常驻应用 + Chrome 轻量扩展」，实现 Chrome 指定 Profile 与 Safari（含 iCloud 同步）之间的**全量、实时、无感双向书签同步**。
* **技术栈**：
  * **macOS 主程序**：Swift 5.9+ / SwiftUI (`MenuBarExtra`) / SQLite（原生 `SQLite3` 或 `GRDB.swift`）
  * **通信桥接层**：独立 Swift CLI 进程（Native Messaging Host）+ **Unix Domain Socket (UDS)**
  * **Chrome 扩展**：Manifest V3 + TypeScript（极简后台 Service Worker，无多余 UI）
  * **分发与安装**：支持本地 Xcode/SwiftPM 编译 + Chrome 开发者模式加载；附带一键注册脚本（`scripts/install.sh`）以便后续开源分享。

### 核心架构：双进程解耦通信链路
由于 Chrome 的 Native Messaging 机制会在扩展启动时**自动拉起子进程**并在关闭时销毁，**严禁**直接将 GUI 主程序注册为 Native Messaging Host，必须采用以下三段式解耦架构：

1. **Chrome Extension (MV3)**：监听 `chrome.bookmarks` 的增删改查事件，通过 `chrome.runtime.connectNative` 与桥接进程通信。
2. **`BookmarkBridgeHost`（轻量 CLI 桥接进程）**：由 Chrome 拉起，仅负责解析 `stdin/stdout` 的 4 字节长度前缀 JSON，并通过本地 **Unix Domain Socket**（`/tmp/bookmark_bridge.sock`）将消息转发给正在运行的菜单栏主程序。
3. **`BookmarkBridge.app`（SwiftUI 菜单栏主程序）**：唯一的状态管理者，负责监听 UDS 消息、监听 Safari 文件变动、执行三方合并、读写本地 SQLite 快照与备份，以及安全回写 Safari `Bookmarks.plist`。

---

## 2. 目录映射与数据模型

### 2.1 根目录全量映射表
仅同步以下两个核心根节点，忽略 Safari 的阅读列表（`com.apple.ReadingList`）和历史记录，避免污染数据：

| 逻辑节点 (`Canonical`) | Chrome 节点 (`id` / `type`) | Safari `Bookmarks.plist` 节点 (`Title`) |
| :--- | :--- | :--- |
| `ROOT_BAR` | `bookmark_bar`（书签栏） | `BookmarksBar`（个人收藏） |
| `ROOT_MENU` | `other`（其他书签） | `BookmarksMenu`（书签菜单） |

### 2.2 统一书签节点模型 (`CanonicalNode`)
SQLite 快照库需维护以下映射表，用于在三方合并中精确追踪每个书签的生命周期：

* `sync_id` (`UUID`)：全局唯一同步标识。
* `chrome_id` (`String?`)：Chrome 侧的节点 ID。
* `safari_uuid` (`String?`)：Safari 侧的 `WebBookmarkUUID`。
* `parent_sync_id` (`UUID`)：父目录的 `sync_id`。
* `node_type` (`folder` | `bookmark`)：节点类型。
* `title` (`String`)：标题。
* `url` (`String?`)：网址（仅 bookmark 有值，对比前需做基础归一化，如去除首尾空格）。
* `order_index` (`Int`)：在同级目录中的排序位置。
* `content_hash` (`String`)：`title + url + parent_sync_id` 的哈希，用于快速判定是否发生修改。
* `last_synced_at` (`Timestamp`)：最后一次成功同步的时间戳。

---

## 3. 核心引擎：三方合并、防误删与 iCloud 兼容

### 3.1 标准三方合并（3-Way Merge）规则
每次同步时，引擎同时读取 **Base（SQLite 上次同步快照）**、**Chrome 当前树**、**Safari 当前树**：

1. **新增判定**：节点存在于 Chrome 或 Safari，但不在 Base 中 → 同步写入另一端，并记录到 Base。
2. **删除判定**：节点存在于 Base，但在 A 端消失、在 B 端未修改 → 从 B 端删除，并从 Base 移除。
3. **冲突判定（双端同时修改）**：节点在 Base 中存在，且 Chrome 和 Safari 相对 Base 均有改动 → **以最新修改时间为准（Last-Write-Wins）**；若一端修改、另一端删除，则**保留修改端**（防止误删有价值的更新）。
4. **首次初始化合并**：当 Base 为空时，执行**安全并集合并**（按 `父路径 + URL` 去重），绝不触发删除操作。

### 3.2 同步前自动备份（防翻车机制）
* 每次执行**写入操作前**，自动将当前的 `~/Library/Safari/Bookmarks.plist` 和 Chrome 当前树导出为 JSON，存入 `~/Library/Application Support/BookmarkBridge/backups/`。
* 采用滚动保留策略（默认保留最近 **30 份**备份，自动清理更早的文件），菜单栏提供「打开备份目录」快捷入口，随时可手动回滚。

### 3.3 Safari iCloud 兼容专项设计（核心难点）
开启 iCloud 后，macOS 的 `SafariBookmarksSyncAgent` 会在后台随时读写 `Bookmarks.plist`。必须严格遵守以下 4 条铁律：

1. **原位打补丁（In-Place Patching），严禁重建文件**：读写 `Bookmarks.plist` 时，必须完整保留原有字典中所有未知字段，尤其是顶层和每个节点下的 `Sync` 字典（包含 `ServerID`、`ServerData`、`Key` 等 iCloud 同步凭证）。**只修改发生变更的节点**，未变更节点的底层字典原封不动。
2. **防抖（Debounce）机制**：使用 `DispatchSource.makeFileSystemObjectSource` 监听 `~/Library/Safari/Bookmarks.plist` 变化，触发后**延迟 3~5 秒**再执行读取，等待 iCloud 批量写入完成。
3. **回声抑制（Echo Suppression）**：主程序向 Safari 写入 plist 后，开启一个 **2 秒的冷却锁**，忽略自身写入触发的文件变更事件，防止死循环。
4. **原子写入**：使用 Swift 的 `Data.write(to: url, options: .atomic)` 写入，确保不会因中途中断导致 Safari 书签文件损坏。

---

## 4. Chrome 多 Profile 支持方案

采用 **「应用端选择 + 扩展端校验」** 的方式：

1. **读取 Profile 列表**：Mac 主程序直接解析 `~/Library/Application Support/Google/Chrome/Local State`（JSON 文件），读取 `profile.info_cache`，获取所有 Profile 的目录名（如 `Default`、`Profile 1`）及显示名称（如“工作”、“个人”）。
2. **绑定目标 Profile**：用户在菜单栏应用的设置中选择要同步的目标 Profile。
3. **扩展侧过滤**：Chrome 扩展在启动时向 Mac 主程序握手，主程序**仅放行已绑定的目标 Profile** 的同步请求，拒绝其他 Profile 的读写。

---

## 5. 极简 UI 与权限引导

### 5.1 菜单栏界面 (`MenuBarExtra`)
* **顶部状态行**：显示当前状态（已同步 / 同步中 / 权限缺失 / 异常）及上次同步时间。
* **核心操作**：`立即同步` 按钮、`开启自动同步` 开关。
* **Profile 切换**：二级菜单选择当前绑定的 Chrome Profile。
* **维护工具**：`查看同步日志`（弹窗展示最近 50 条增删改记录）、`打开自动备份目录`、`退出`。

### 5.2 权限引导与一键安装
* **完全磁盘访问权限检测**：启动时尝试读取 `~/Library/Safari/Bookmarks.plist`。若无权限，弹出简洁引导窗口，提供一键跳转按钮（调用 `x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles`）。
* **一键配置脚本 (`scripts/install.sh`)**：自动生成 Native Messaging 的 Manifest JSON 文件，并写入 `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.bookmarkbridge.host.json`，自动填入扩展 ID 和 CLI 路径。

---

## 6. 推荐代码仓库结构

```text
BookmarkBridge/
├── macos/                          # SwiftPM / Xcode 工程
│   ├── BookmarkBridgeApp/          # SwiftUI 菜单栏主程序 (UI + 权限引导)
│   ├── BookmarkBridgeCore/         # 核心库 (Safari Plist Patcher, 3-Way Merge, SQLite, Backup)
│   ├── BookmarkBridgeHost/         # 轻量 CLI (Chrome Native Messaging <-> UDS 转发)
│   └── Tests/                      # 单元测试 (重点测试 Plist 原位修改与三方合并)
├── chrome-extension/               # Chrome Manifest V3 扩展 (TypeScript)
│   ├── manifest.json
│   ├── src/background.ts           # 监听 chrome.bookmarks + Native Messaging 通信
│   └── src/protocol.ts             # 通信协议类型定义
└── scripts/
    └── install.sh                  # 编译 Host 并注册 Native Messaging Manifest
```

---

## 7. 分阶段施工指令（Milestones）

请严格按以下 4 个阶段逐步交付，每完成一阶段并验证通过后再进入下一阶段：

### Phase 1：Safari Plist 引擎与单元测试
* 实现 `SafariPlistStore`：读取 `Bookmarks.plist` 并转换为 `CanonicalNode` 树；实现**原位 Patch 写回**（完整保留 `Sync` 元数据）。
* **验收标准**：在测试目录复制一份真实的 `Bookmarks.plist`，执行增/删/改操作后，能用 `plutil -lint` 校验通过且未丢失 `Sync` 字段。

### Phase 2：三方合并引擎 + SQLite 快照 + 自动备份
* 实现 `SyncEngine`（三方合并算法、首次并集去重、冲突取最新）与 `BackupManager`。
* **验收标准**：编写覆盖“新增、删除、双端冲突、首次合并”的单元测试全部通过。

### Phase 3：Chrome 扩展 + Native Messaging 桥接
* 实现 `chrome-extension`（监听书签变更、接收全量/增量应用指令）与 `BookmarkBridgeHost`（stdin/stdout ↔ UDS 转发），并编写 `scripts/install.sh`。
* **验收标准**：Chrome 开发者模式加载扩展后，在 Chrome 新增一个书签，Mac 端 CLI/UDS 监听端能实时收到 JSON 事件并能反向在 Chrome 创建一个测试书签。

### Phase 4：SwiftUI 菜单栏应用与联调
* 组装 `BookmarkBridgeApp`：集成 `MenuBarExtra`、多 Profile 读取、完全磁盘访问权限引导、`FSEvents` 防抖监听与回声抑制，完成端到端真实同步联调。