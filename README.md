# BookmarkBridge

> macOS 原生菜单栏常驻应用 + 轻量级 Chrome MV3 扩展，实现 **Safari（含 iCloud 同步）** 与 **Google Chrome（支持多 Profile）** 之间的**无重复、增删改、文件夹与书签顺序完全一致**的双向书签同步，并针对低频书签变动做到**近乎零资源占用**。

## 核心特性

- **防重复 + 全量生命周期同步**：
  - 首次合并采用**安全并集**（绝不触发删除），基于安全 URL 归一化（去空白、协议/域名小写、去默认端口 `:80`/`:443`、仅根路径 `/` 等价、严格保留子路径/Query/`#fragment`）与同父目录去重，防止重复书签。
  - 日常同步采用标准 **3-Way Merge**，完整支持新增、修改、移动、删除同步；一端修改另一端删除时自动**保留修改端**；双端同时修改按最新时间（LWW）裁决（平局默认 Chrome 优先，可配置）。
  - 支持双端离线新增同一书签自动配对去重，以及双端文件夹互移防环检测。
- **文件夹与书签顺序完全一致**：
  - 将每个目录的有序子节点列表（同时覆盖文件夹与书签）作为独立属性进行三方合并，拖拽排序双向精准一致，且插入新书签不会误判兄弟节点修改。
- **Safari iCloud 原生兼容（默认 iCloud 安全模式）**：
  - 在现代 macOS（`CloudKitMigrationState = 3`）下，Safari 使用私有 CRDT（`WBBookmarkSyncData` / `WBSCRDTGeneration` / `WBSCRDTPosition`）与私有 XPC 向 iCloud 同步；外部进程直接改写 `Bookmarks.plist` 容易导致 iPhone 端收不到修改或旧文件夹复活。
  - 因此默认采用 **iCloud 安全模式（只读 Safari + 虚拟中枢多 Chrome 互通）**：
    - 绝不直接改写 `~/Library/Safari/Bookmarks.plist`，100% 保护 Mac ↔ iPhone Safari 的 iCloud 原生同步；
    - Safari / iPhone 的增删改与排序实时同步到所有已勾选 Chrome 配置文件；
    - 多个 Chrome 配置文件之间通过本地 SQLite 虚拟中枢实时双向互通（且 Chrome 新增书签不会被 Safari 误删）；
    - 菜单栏提供一键 **「导出书签给 Safari 导入 (HTML)...」**，通过 Safari 官方导入走原生 CloudKit 事务推送至 iPhone。
  - 若未开启 Safari iCloud 同步，也可在菜单栏手动切换为 **双向原位写回模式**（保留全部 `Sync` 元数据、`com.apple.ReadingList` 与 `History`，支持退出落盘或实时落盘）。
- **多重防翻车机制**：
  - **写前自动备份**：每次写入前自动原始备份 `Bookmarks.plist` 与 Chrome 书签树 JSON 至 `~/Library/Application Support/BookmarkBridge/backups/`（滚动保留最新 30 份）。
  - **批量删除硬熔断**：单次计划向任一端删除超过 10 条且超过总数 15% 时自动暂停，弹出明细预览确认框由用户决定放行或取消。
- **极低资源占用（Zero Polling）**：
  - **100% 事件驱动、零定时轮询**：Safari 侧使用目录级 `FSEvents`（5 秒防抖 + 10 秒休眠唤醒宽限期），Chrome 侧仅监听 `chrome.bookmarks` 事件（1.5 秒聚合防抖），`BookmarkBridgeHost` 阻塞式等待 EOF，空闲 CPU 占用趋近于 `0%`。
  - macOS 端零第三方 Swift 依赖（直接调用系统 `SQLite3`、`CryptoKit`、`FSEvents`、`SwiftUI`、`SMAppService`），Chrome 扩展打包产物仅 ~16 KB。
- **Chrome 多 Profile 同时互通同步**：
  - 读取 Chrome `Local State` 列表，支持在菜单栏**同时勾选多个 Chrome 配置文件**（如工作号 + 个人号），各 Profile 维护独立的三方合并快照，通过 Safari 中枢实现多端全量互通、顺序一致；结合账号信息与本地 `Bookmarks` 指纹自动识别当前窗口（未登录 Google 账号亦可识别），扩展图标内置极简状态 Popup 支持一键加入同步列表。

---

## 架构概览

```text
Chrome Extension (MV3, Event-Driven + Minimal Popup)
        ↕  stdin/stdout (4-byte LE length + JSON)
BookmarkBridgeHost (Stateless Swift CLI, Zero-CPU idle forwarder)
        ↕  Unix Domain Socket (/tmp/bookmark_bridge.sock, 0600)
BookmarkBridge.app (SwiftUI MenuBarExtra, 唯一状态管理者)
        ├── 3-Way Merge Engine (内容 + 目录级顺序合并 + 熔断保护)
        ├── SQLite3 Snapshot & Audit Logs
        ├── BackupManager (滚动 30 份自动备份)
        ├── SafariPlistStore (原位 Patch + 原子写入)
        └── SafariFileWatcher (FSEvents 零轮询监听 + 防抖 + 回声抑制)
```

---

## 环境要求

- macOS 13.0+（Apple Silicon / Command Line Tools 或 Xcode）
- Node.js 18+（仅用于编译 Chrome 扩展）
- Google Chrome + macOS Safari

---

## 快速安装与使用

### 1. 构建并加载 Chrome 扩展

```bash
cd chrome-extension
npm install
npm run build
```

打开 Chrome 访问 `chrome://extensions/`：
1. 打开右上角 **开发者模式（Developer mode）**。
2. 点击 **加载已解压的扩展程序（Load unpacked）**，选择本仓库下的 `chrome-extension/` 目录。
3. 复制卡片上显示的 32 位 **扩展程序 ID**（例如 `abcdefghijklmnopabcdefghijklmnop`）。

### 2. 编译打包并一键注册 Native Messaging Host

回到仓库根目录执行（替换为你刚复制的扩展 ID）：

```bash
./scripts/install.sh <你的32位Chrome扩展ID>
```

脚本会自动完成：
1. Release 编译并打包 `BookmarkBridge.app`（`LSUIElement = true`，仅驻留菜单栏不占 Dock），并安装至 `/Applications/BookmarkBridge.app`（若无写权限则安装至 `~/Applications/BookmarkBridge.app`）。
2. 自动生成并写入 `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.bookmarkbridge.host.json`。

> **提示（保留 TCC 权限不掉）**：可在「钥匙串访问」创建一个名为 `BookmarkBridge` 的本地代码签名证书（或设置环境变量 `CODESIGN_IDENTITY="..."`），`scripts/package-app.sh` 会自动使用该证书签名，避免后续重新编译后 macOS 重置完全磁盘访问权限。

### 3. 启动并授予完全磁盘访问权限

1. 打开 `BookmarkBridge.app`（首次启动会在菜单栏出现同步图标）。
2. 点击菜单栏图标 → **授予完全磁盘访问权限...** → 在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中勾选 `BookmarkBridge.app`。
3. 回到 `chrome://extensions/` 点击扩展卡片上的**刷新按钮**完成首次握手。
4. 在菜单栏选择目标 **Chrome 配置文件**，点击 **立即同步** 即可完成首次安全并集合并。

### 4. 可选：运行 Safari + iCloud 真机安全探针

默认情况下，为防止 Safari 运行时内存缓存覆盖或 iCloud 回滚，App 使用**「Safari 退出时自动写入」**模式（Safari → Chrome 始终实时同步）。

你可以运行内置的安全探针子命令（自动备份原 `Bookmarks.plist`，仅在 `BookmarksMenu/_BookmarkBridge_Probe` 隔离文件夹中测试增删改和排序）：

```bash
/Applications/BookmarkBridge.app/Contents/MacOS/BookmarkBridgeHost --safari-probe add
/Applications/BookmarkBridge.app/Contents/MacOS/BookmarkBridgeHost --safari-probe edit
/Applications/BookmarkBridge.app/Contents/MacOS/BookmarkBridgeHost --safari-probe reorder
/Applications/BookmarkBridge.app/Contents/MacOS/BookmarkBridgeHost --safari-probe cleanup
```

如果实测在 Safari 打开状态下修改也能稳定同步至 iCloud 且不被回滚，可在菜单栏 **Safari 写入模式** 中切换为「Safari 运行中实时写入」。

---

## 本地开发与测试

```bash
# 运行 macOS 全量单元与集成测试（包含 Safari Plist 原位打补丁 + plutil -lint、三方合并、SQLite、备份、UDS 真实子进程桥接、SyncCoordinator 端到端测试）
./scripts/test-macos.sh

# 校验并构建 Chrome 扩展
cd chrome-extension && npm run typecheck && npm run build

# 单独打包 Release .app 至 dist/BookmarkBridge.app
./scripts/package-app.sh

# 卸载（默认保留本地备份目录）
./scripts/uninstall.sh
```

> 具备完整 Xcode 的环境也可直接在 `macos/` 目录下运行 `swift test` / `swift build`；仅安装 Command Line Tools 的环境推荐使用 `./scripts/test-macos.sh` 和 `./scripts/build-macos.sh`。

---

## 数据与隐私

- 本项目完全在本地运行，**不连接任何第三方服务器，不收集任何遥测数据**。
- 本地状态数据库、日志与自动备份均存放在 `~/Library/Application Support/BookmarkBridge/`。
- UDS 本地套接字权限为 `0600`（仅当前用户进程可读写）。

## License

[MIT](./LICENSE) · 架构设计详案见 [docs/architecture.md](./docs/architecture.md)
