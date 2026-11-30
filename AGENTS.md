# AGENTS.md

## 这是什么

Agent 灵动岛（LinglongtaiHUD）——跑在 macOS 刘海区的本地 Agent 状态层。SwiftPM 工程，四个 target：

- `LinglongtaiHUD` 岛本身（App）
- `Linglongtaictl` Hook 桥接 CLI
- `LinglongtaiShared` 几何 / 动效 / 事件映射 / 批准协议
- `LinglongtaiAcceptance` 独立验收

## 不可违背

- 不推测进度百分比，不伪造完成态。状态只来自真实事件。
- 不仿制厂商 Logo。图标从本机已安装应用读取，未安装则用通用占位。
- 不压缩摄像头避让区，两侧保持 12pt。
- 没有真机或真实数据支撑时，不要写"已验收"，只写"未验证"。

## 验证分级

按改动规模选级，**不要每次都跑全套 1100+ 项隔离检查**。

| 级别 | 适用范围 | 最低要求 |
| --- | --- | --- |
| L1 参数微调 | 数值、颜色、间距、圆角、单一动效曲线的常数 | `swift build` 通过 + 启动肉眼确认，不强制全套检查 |
| L2 布局与动效逻辑 | 组件结构、状态切换分支、多帧时序 | build + 相关 target 的检查 + 在验收记录写清改了什么 |
| L3 协议与状态机 | Hook 映射、TaskStore、ApprovalRelay、批准闭环 | 全套隔离检查 + 独立源审 + 真实事件证据 |

只有 L3 才触发完整检查。历史上因为所有改动都走 L3，迭代节奏被拖慢，这条是本文件存在的主要原因。

## 豆包数据源（已接入，不要重复实现）

豆包**没有** Hook、没有 CLI 事件、没有审批通道。它走的是一条完全独立的路径：只读它自己写在本地的 Agent 模式轨迹。

- 实现在 `Sources/LinglongtaiShared/DoubaoTrajectory.swift`（解析 + 状态推导）与 `DoubaoTracker`（去重轮询）。
- 接线在 `TaskStore.consumeDoubaoTrajectories()`，走 3 秒节流的主轮询。
- `HookEventMapper` 对 `.doubao` 依然必须返回 nil —— 那条断言是对的，不要"修"掉它。豆包不经过 hook 通道。
- 只读取 `role` 和 `function.name`。对话内容、工具输入输出、路径一律不读、不存、不落日志。
- 轨迹行内没有时间戳，新鲜度只能靠文件 mtime；因此"长时间无更新"必须报**未知**，绝不能报完成。
- 阈值是实测经验值（收养 10 分钟 / 未知 4 分钟 / 放弃 20 分钟），改之前先看真实轮次的静默时长。
- 单向只读：**不能在岛上批准豆包的请求**，这条限制不要试图绕过。

## Grok Bot 数据源（已接入，不要重复实现）

Grok Bot（bundle id 确实是 `com.anysphere.sand`）同样没有 Hook、没有审批通道，走和豆包一样的只读轮询。

- 实现在 `Sources/LinglongtaiShared/GrokBotActivity.swift`，与豆包共用 `consumeDoubaoTrajectories()` 的 3 秒轮询。
- 数据：`~/Library/Application Support/Grok Bot/sand-client-persistence/` 下文件名是存储键的 base32，键含 `.transcript.replicas.<agentId>` 的是对话副本。
- 只读 `kind`、`role`、`message.type`、`timestampMs`、`isStreaming` 以及 widget/secret 是否已作答。消息正文一律不读、不存、不落日志。
- 没有结束信号：机器人回复后静默 45 秒才算已完成；只有用户消息、4 分钟没回复报**未知**。
- 不能在岛上回复 Grok Bot。

## Antigravity 数据源（已接入，不要重复实现）

Google Antigravity（`com.google.antigravity` / `com.google.antigravity-ide`）的运行状态与会话标题走只读本地 SQLite + 元数据轮询；单次审批则通过可选装的 `~/.gemini/config/hooks.json` `PreToolUse` 桥接显式开启。

- 状态轮询：实现在 `Sources/LinglongtaiShared/AntigravityActivity.swift`，与豆包、Grok Bot 共用 `consumeDoubaoTrajectories()` 的 3 秒轮询；会话标题在 `ConversationTitles.antigravitySnapshot()` 读取。
- 扫描 `~/.gemini/antigravity`、`~/.gemini/antigravity-ide`、`~/.gemini/antigravity-cli` 下的 `conversation_summaries.db`（仅顶层会话 `parent_conversation_id = '' AND nesting_depth = 0`，过滤子代理）、`conversations/<id>.db` 的整数状态列（`idx, step_type, status`，其中 `status = 9` 对应待用户批准/回答）以及 `transcript.jsonl` 的工具名分类。
- 提示词、回复正文、思考过程、文件路径、命令参数与工作区 URI 一律不进入持久化任务或事件日志。
- 单次审批中继（可选）：`script/install_hooks.py --providers antigravity --approval-relay --apply` 写入 `linglongtai-approval` `PreToolUse`（`matcher: "run_command"`）。仅拦截 `BypassSandbox: true` 且非敏感参数的命令，30 秒无人响应或 HUD 不活跃时回传 `{"decision":"ask"}` 退回 Antigravity；常规沙盒命令原样放行 `{}`；跨工作区文件白名单与提问仍回 Antigravity 处理。

## 协作边界

本目录同时可能有另一个 Agent 会话（WorkBuddy）在改动同一棵树。

- 动手前先看 `git log` 和 `git status`，避免覆盖别人的改动。
- 不要回滚或 amend 你不认识的提交。
- 一个功能点结束后就提交，不要攒着。

## 改动必须落在本目录

协作 Agent（包括 WorkBuddy）的产出**只能写进本仓库**，不能在别处另起一副副本。项目是一个整体，不允许出现第二份真相。

- 源码、文档、脚本一律改这里的文件，不走旁路补丁，不做影子目录。
- 外部工作区只允许放临时探针 / 调试日志，且最终结论要回到本仓库落地。
- 交付前 `git status` 必须是自己负责的那部分被提交，别人的未提交改动不要替他提交。

## git 约定

- 提交粒度：一个功能点一次提交，注明改动级别（如 `L1`）。
- 禁止提交 `.build/`、`dist/`、`.DS_Store`、运行时数据目录。
- 不要 `--amend`、不要 `--force`。
- 对外版本号走 semver；日期串（`20261006.5`）只作 build 号，不是版本。
