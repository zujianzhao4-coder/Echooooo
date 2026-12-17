# Echooooo (`echo-bean`) 全栈产品审视与 AI-Native 架构升级方案（2026-12）

> 审视基准：`echo-bean` 当前 `main` 工作区（含 FoloToy AI Passport v1.6 固件/BLE 增量代码）
> 目标版本：**v1.6.0**（全平台版本真相源统一）

---

## 1. 全栈产品经理核心诊断（Executive Summary）

本次从 **交互链条、极致无感化（Zero-Friction）、AI-Native 范式跃迁、现代代码架构、全平台上线闭环（iPhone + Apple Watch + macOS）** 五大维度对整个代码库（后端 8,782 行、Mac SwiftUI 客户端 15,000+ 行、iOS/Watch/Core 9,000+ 行、CI/打包脚本与固件协议）做了源码级实证审计，定位出 **8 项 P0 级阻断与体验断点** 及完整的演进路线：

| 优先级 | 维度 | 审计发现（源码级实证） | v1.6.0 落地改造 |
|---|---|---|---|
| **P0** | 视频链接收录 / 无感化 | `mac-app/build_runtime.sh` 仅打包 Python 模块 `yt_dlp`，未放入 `bin/yt-dlp`；`backend/video_clipper.py` 却只探测外部 CLI `yt-dlp`，导致独立 DMG 在干净 Mac 上直接报 `brew install yt-dlp` | `video_clipper.py` 增加 `yt_dlp.YoutubeDL` 进程内 Python API 自动回退；`/api/health` 暴露 `yt_dlp_mode`；`build_runtime.sh` 冒烟测试强校验 `yt_dlp_ready == True` |
| **P0** | 一级入口 / 交互链条 | Mac 粘贴链接需 **4 次点击**（`+` 菜单 → 弹窗 → 手动粘贴/点按钮 → 提交），无菜单栏入口、无全局快捷键、无 URL 拖拽、无主动剪贴板感知；查看历史日期时提交链接会导致卡片「消失」 | 顶栏双核心一级入口（**粘贴链接**与**现场录音**并列）+ 统一 **AI-Native Omnibox (`⌘K`)** + 剪贴板智能感知胶囊 + 菜单栏一键收录 + `⌘⇧V` 跨页直达 + 窗口 URL 拖拽 + 自动跳转至今日 |
| **P0** | 核心阅读交互 | Mac 左侧点击时间线卡片仅改 `selectedTaskId`，`canvasMode` 锁死在 `.dailyReview`，用户点卡片打不开详情 | 点击卡片即时切换 `.singleRead` 详情视图，顶部提供清晰的 `← 返回今日复盘` 导航 |
| **P0** | 数据安全 / 状态持久化 | Mac 录音存于临时目录，后端失败时直接 `removeItem` 删除录音；标星高光与待办勾选仅存内存/UserDefaults 不落后端 | Mac 录音落盘至持久化待传队列并在后端恢复后自动重试；新增 `POST /api/segments/{id}/highlight` 与 `PATCH /api/daily/{date}/todos` 跨端持久化 |
| **P0** | 实时流式进度 / 性能 | 视频解析只有 `queued/processing/done` 粗粒度状态；Mac 每 3s 发 8 个 HTTP 轮询触发 `ipconfig`/`rclone` 子进程风暴；`async def` 上传路由同步阻塞 Uvicorn 事件循环 | 新增 `GET /api/events` SSE 实时流式阶段推送（6 阶段百分比+封面预览）；`asyncio.to_thread` 解除事件循环阻塞；缓存 LAN/rclone 探测与一次性 `init_db()` |
| **P0** | AI-Native 能力 | 仅有单轮 `/api/ask` 与每日批量总结；无单条结构化洞察卡片/金句/行动项/闪卡、无单条记忆多轮对话追问、无跨日相关记忆关联；iOS 引用卡片不可点击 | 新增 `backend/memory_ai.py`（SQLite FTS5 BM25 索引 + 单条洞察/闪卡 + 单条多轮对话 + 相关记忆推荐 + 多轮跨记忆追问），Mac 与 iOS 详情页全面接入，iOS 引用卡片可点击直达 |
| **P0** | Swift 并发与稳定性 | `BonjourSyncManager.resolveViaNWConnection` 存在 `CheckedContinuation` 竞态崩溃隐患；`BackendProcessManager` 在 `@MainActor` 上同步执行最多 21 次 `lsof`；`PassportBLEMacManager` 在主线程调用 `bleQueue.sync` | 全部迁移至非阻塞异步/锁隔离执行；iOS 剪贴板改用 `detectPatterns` + `PasteButton` 消除系统权限弹窗骚扰 |
| **P0** | 全平台上线阻断 | iOS/Watch 缺失 1024×1024 图标、全平台缺失 `PrivacyInfo.xcprivacy`、`ITSAppUsesNonExemptEncryption` 缺失、macOS 缺失 Hardened Runtime/公证/Sequioa `NSBonjourServices`、版本号 7 处割裂（1.0~1.6）、$0 SideStore 单 IPA 混装 Watch 触发 3 App ID 陷阱 | 统一 `VERSION=1.6.0` + 同步/校验脚本；自动生成全出血不透明 iOS/Watch 1024 图标；补齐 3 端 `PrivacyInfo.xcprivacy` 与合规 `Info.plist`；macOS 内向外签名/公证/Entitlements/Homebrew Cask；CI 双轨输出 SideStore 精简 IPA + 完整 Watch IPA + App Store 商业流水线 |

---

## 2. 一级入口与交互链条重构（Before vs After）

### 2.1 视频/音频链接收录链路对比

| 交互触点 | 改造前（v1.5.0） | 改造后（v1.6.0） |
|---|---|---|
| **Mac 主工作台** | 藏在右上角 `+` 下拉菜单 → 弹窗 → 手动粘贴 → 提交（**4 次点击**） | 顶栏**一级主按钮「粘贴链接」**（与「现场录音」并列）+ 顶栏 **Omnibox 直接粘贴即收录**（**1 次点击 / 直接回车**） |
| **剪贴板无感感知** | 无；打开弹窗也不自动读剪贴板 | 激活窗口或切换前景自动静默检测抖音/B站/YouTube/小红书/播客/音视频直链，顶部优雅浮出轻量胶囊「检测到 B站 链接 · 一键收录并 AI 提炼」 |
| **全局/跨页触达** | 菜单栏无入口；仅 Records 页隐藏 `⌘V`；窗口仅支持拖本地音频 | 菜单栏顶部一键收录剪贴板链接；任意页面支持 `⌘⇧V` 立即收录；窗口直接支持从 Safari/Chrome 拖入 URL |
| **iOS 主界面** | 仅在 Tab 1 空闲底栏可见，录音时隐藏，Tab 2 缺失；直接读剪贴板触发系统弹窗 | Tab 1 首页与 Tab 2 记忆列表顶部均为**一级主入口**；采用 `detectPatterns(.probableWebURL)` + 原生 `PasteButton` 零权限打扰 |
| **解析过程反馈** | 黑盒 `正在获取并整理内容...`（可卡 3–5 分钟无反馈） | SSE 实时流式 6 阶段进度：`解析链接` → `获取封面与元数据` → `提取音轨/字幕` → `本地 ASR 转写` → `AI 提炼金句/行动项/闪卡` → `同步知识库`，完成后平滑落入时间线并可立即追问 |
| **平台覆盖** | YouTube / B站 / 抖音 / 小红书 / 网页 | 新增 **小宇宙/Apple Podcasts/RSS 播客音轨直提** + **MP3/M4A/WAV/MP4 音视频直链快速通道** + 封面图持久化 + 繁体/AI 中文字幕覆盖 |

---

## 3. 极致无感化（Zero-Friction / "It Just Works"）清零清单

1. **后端自启与自愈**：
   - `BackendProcessManager.swift` 消除主线程阻塞 `lsof` 探测，采用后台异步端口探测 + 指数退避重启 + 活跃健康看门狗。
   - `backend/__main__.py` 独立启动支持端口冲突自动回退（`8765..8785`）。
   - `backend/server.py` `lifespan` 启动自动修复上次异常退出遗留的 `queued`/`processing` 僵尸任务。
   - 新增 `GET /api/diagnostics` 与 `POST /api/diagnostics/repair`，前端以**零黑话卡片**呈现状态并提供「一键自动修复」（修复卡死任务、检测本机 Ollama/LM Studio、下载本地 ASR 模型、压缩修复数据库）。
   - FastAPI 注册全局异常处理器，杜绝任何 Traceback 或 CLI 命令泄漏给终端用户。
2. **数据永不丢失**：
   - Mac 端本地录音迁移至 `Application Support/Echooooo/PendingUploads/` 持久化目录并在网络/后端恢复时自动重传。
   - iOS 同步队列引入指数退避并在队列页展示温和可读的失败原因与一键重试。
3. **硬件与跨端无感连接**：
   - Bonjour `_echobean._tcp` 同时补齐 macOS 15 Sequoia `NSBonjourServices` 声明与 iOS `NSAllowsLocalNetworking`。
   - 侧边栏多设备中枢支持多台 ESP32 / FoloToy AI Passport / Plaud / iPhone / Apple Watch 展开管理，移除单设备硬编码 ID 限制与消费级界面上的 CLI/Xcode/端口号黑话。
   - iOS BLE 配网默认端口从错误的 `8766` 统一修正为 `8765` 并默认开启自动发现（`useAutoDiscovery = true`）。
   - Apple Watch 支持独立离线录音（`WKRunsIndependentlyOfCompanionApp = true`）、来电/Siri 中断自动恢复保存、以及表端一键「标记高光时刻」通过 `WatchConnectivity` 无感同步回 iPhone 与 Mac。

---

## 4. AI-Native 个人外脑工作台跃迁

1. **顶部统一 AI-Native Omnibox (`⌘K`)**：
   - 合并原先割裂的「单日搜索框」与「只读 Ask 按钮」为一个真正的智能指令栏，实时意图识别：
     - **输入/粘贴链接** → 展示平台识别标签，回车直接触发流式解析与 AI 提炼；
     - **输入关键词** → 即时过滤与跨日检索；
     - **输入自然语言问题 / `⌘↵`** → 进入多轮跨记忆 AI 对话，附带可点击跳转的录音/视频/Obsidian 引用来源。
2. **单条记忆 AI 结构化洞察与学习卡片**：
   - 录音与视频详情页顶部呈现结构化 AI 洞察面板：**一句话核心总结**、**关键要点**、**高光金句**、**可执行行动项**、**主题标签**、以及可翻转交互的 **AI 记忆闪卡（Flashcards）**；离线/无 API Key 时自动启用本地高质量结构化提炼回退，保证永远可用。
3. **单条记忆 AI 多轮追问（Per-Memory Chat）与相关历史记忆（Related Echoes）**：
   - 详情页内置「向这条记忆提问」交互区与快捷提示词（提炼核心观点 / 提取行动项 / 生成复盘笔记 / 发现盲区），支持多轮上下文追问。
   - 自动通过 SQLite FTS5 + 主题标签发现历史相关录音与视频记忆，一键穿越关联上下文。

---

## 5. 代码架构现代化与 Rust 引入的第一性原理评估

### 5.1 为什么不在 v1.6–v2.0 引入 Rust（PyO3 / UniFFI）？

经对当前工具链（本机已装 `rustc`/`cargo`、Swift 6.4、Python 3.12、Xcode 27.2）与全平台打包链条的实证评估，结论明确：**在 v1.x–v2.0 阶段引入 Rust 为净负 ROI，应坚持「Swift `EchoBeanCore` + Python 异步模块 + SQLite FTS5 + 已打包 `onnxruntime`」的现代原生架构**：

| 维度 | 引入 Rust (`UniFFI` / `PyO3`) | 现代原生架构（本次落地） |
|---|---|---|
| **跨平台打包与公证复杂度** | 新增第 4 套工具链（`cargo` + `uniffi-bindgen`/`maturin`），需为 macOS (`arm64`/`x86_64`)、iOS (`arm64`/sim)、watchOS (`arm64`/`arm64_32`) 构建 Fat XCFramework 并处理 PyInstaller wheel 与公证签名链 | 零新增工具链，`SwiftPM` + `Xcode` + `PyInstaller` 闭环清晰稳定，CI 构建时长更短 |
| **音频 VAD 与 DSP 性能** | 重写已有逻辑且引入跨边界 FFI 拷贝开销 | `ios/EchoBeanCore` 的 `VADDetector` 已实现三端复用；后端取消对裸 IMA-ADPCM 无效的 `ffmpeg` 探测并改用 stdlib `wave` 封装，直接削减 75% 音频预处理开销 |
| **全文检索与语义召回** | 引入 `tantivy` 会导致与 SQLite 双写状态分裂、破坏单文件事务备份 | Python 内置 SQLite **FTS5 (BM25)** + 增量 Obsidian mtime 索引实现毫秒级检索，且零外部二进制依赖；后续语义向量可直接复用已打包的 `onnxruntime` + `numpy` |
| **何时应启动 Rust 演进（明确触发器）** | **仅当** Echooooo 拓展至 Windows/Linux/Android 并决定用单一原生 Rust Daemon（`axum + rusqlite + ort + tantivy`）整体替代 ~300MB PyInstaller 后端时启动，避免构造「半吊子 FFI 孤岛」 | 当前聚焦 Apple 生态（Mac + iPhone + Watch）+ 开源硬件极速迭代与商业上架 |

### 5.2 本次落地的核心现代化工程重构

- **后端分层解耦**：新增 `backend/event_bus.py`（SSE 事件总线）、`backend/diagnostics.py`（诊断与一键自愈）、`backend/memory_ai.py`（FTS5 检索、单条洞察/闪卡、多轮记忆对话、相关记忆），并新增 `pyproject.toml` + `backend/requirements.txt` 统一依赖与 pytest 发现范围。
- **事件循环与存储优化**：`async def` 音视频上传路由统一通过 `asyncio.to_thread` 卸载阻塞 I/O；`storage.py` 改为路径级一次性 `init_db()` + FTS5 同步触发；LAN IP 与 `rclone` 状态带 TTL 缓存，根治 3 秒轮询导致的 CPU/子进程风暴。
- **Swift 并发与复用升级**：Mac 端复用 `EchoBeanCore.URLSchemeParser.extractSharePayload` 消除重复 URL 解析；新增 `ClipboardLinkMonitor` 与 `SSEEventClient`；全量消除主线程同步 `lsof`、主线程 `/dev` 扫描、`bleQueue.sync` 死锁风险及 `CheckedContinuation` 双重 resume 竞态；清理废弃的 `LiveTasksView.swift` 与 `DailyDigestView.swift`。

---

## 6. 全平台上线与分发闭环概览

详细可执行手册与审批清单见 [`docs/RELEASE_AND_DISTRIBUTION_PLAYBOOK.md`](./RELEASE_AND_DISTRIBUTION_PLAYBOOK.md)，仓库内已同步落地：
- 统一版本真相源 `VERSION` (`1.6.0`)、`scripts/sync_version.py`、`scripts/verify_release_readiness.py`
- iOS 与 watchOS 全出血不透明 1024×1024 App Icon（`mac-app/generate_icon.py --ios-icon`）
- iOS / watchOS / macOS 三端 `PrivacyInfo.xcprivacy` + 合规 `Info.plist` + Shared Xcode Schemes
- macOS Hardened Runtime Entitlements + 内向外签名与 `notarytool` 公证支持 + Homebrew Cask 模板
- GitHub Actions 双轨分发流水线（$0 SideStore iPhone-only IPA + 完整 Watch IPA + $99 TestFlight/App Store + macOS 公证发布）
