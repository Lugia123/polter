# Codex 单次任务启动及纯文本回执（macOS）

此入口只用于可信本机 Polter worker，Python 3.11+、Codex CLI 支持
Responses 自定义 provider、`--no-daemon` 和受信 `UserPromptSubmit` / `Stop` hooks（Codex 0.163+；真机 CLI 0.174.0）。
需要支持 task channel、`task_list`、`task_detail.dispatches` 的 Polter。
shim 已在指定 loopback URL 运行；本入口不启动 Chrome/shim，也不改变
Polter 的角色、任务或全局 Codex 配置。

## 推荐：临时自定义 launcher

总管在一个专用验收任务中创建 worker，先配置一个临时 launcher：

- base: `codex`
- command: 本文件同目录的 `codex-task-launch.py` **绝对路径**（可执行）
- args: 空（Polter adapter 的参数会原样经 wrapper 传给真正的 CLI，
  其中角色的 `-m` 被本次 `gemini-web` 替代）
- env:
  - `POLTER_WEB_GROUP=polter`
  - `POLTER_WEB_TASK=3664`（改成实际已建的任务，非 0）
  - `POLTER_WEB_PROMPT=请仅回答 测试回执-3664-唯一标识`（每次新绑定都选唯一全文）
  - `POLTER_WEB_BASE_URL=http://127.0.0.1:18732/v1`（默认为 8731）

按正常方式将临时 launcher 启用于 worker 的角色，再以 `role_launch`
传其 launcher key，等待 CLI 连上、该终端实际占有指定任务的所有者（单 worker 或 squad lead）席位。
当前 Polter 的 worker task_list 只展示 owner 的开放任务；非 lead 无法验证
该任务仍开放时会拒绝，不会因找不到任务而退回公共频道。
不要让其他用户输入或启动通知使用上述唯一文本。总管用
`task_dispatch` 给该席位发送 **完全相同** 的 text；不要使用
`terminal_send` 或把任务号塞进模型的输出作为路由。

验证该任务频道有一条来自该 worker 的原文回答（非总管或脚本伪造身份）。
无需提示模型调用任何工具；payload 中即使含有 JSON、工具名、任务号、
@名字，也只有正文作为单个 `group_post.text`，不解释、不传 mention。
收到一次后停用临时 launcher；不要将同一个绑定留作生产多轮 worker。
如果任务派单发生在启动完成前，等到连接稳定后再派。

## 已占席的终端

也可在其 shell 内手动启动专用角色（不是总管终端）：

```sh
export POLTER_WEB_GROUP=polter POLTER_WEB_TASK=3664
export POLTER_WEB_PROMPT='请仅回答 测试回执-3664-唯一标识'
export POLTER_WEB_BASE_URL=http://127.0.0.1:18732/v1
polter +launch dev-worker codex --launcher=web-receipt
```

这里 `web-receipt` 是上面已配置且启用的 launcher key。不要 resume
旧 session，不要使用 exec 模式、profile 或另一个 provider。单次 flags
由 wrapper 附加；Polter 自带 SessionStart/Stop 等 hooks 及其 trust
保持原 group #0，新增 UserPromptSubmit/Stop 的 group #1 及各自精确 trust hash。
不覆盖 notify 或写 Codex 用户配置，不使用绕过 hook trust 的参数。
CLI 与 Python 都必须在该 worker 的 PATH 中；需专属 CLI 进程而非共享 daemon。

## 守卫与故障

- 用真实终端继承的 Polter Unix socket/token 鉴权（native line RPC，
  kind=hook），启动记录终端 ID，回执再次验证 ID、Codex session、
  群、仍开放任务和当前席位。task_list 从默认第一页开始，后续仅使用
  真实返回的末行 task ID 为 before（不是传 task+1；该 cursor 必须实际存在）。
  不是新开一个模型工具客户端。
- 只接本次 CLI 的 UserPromptSubmit 和初始 Stop；前者须与预置 prompt、
  gemini-web model 匹配，后者须有同一 session_id/turn_id、model，
  stop_hook_active=false，且携带 last_assistant_message。最新可见派单记录的
  seat/text/sent 及非空 session 前缀一致。Codex 首次派单时 session
  尚未宣告可以为空；回执时必须有真实匹配 session。
- 本地通知命令和绑定文件是信任边界。与 Polter terminal token 一样，
  能执行本地任意程序的同一 OS 用户不在隔离边界内；不得把本脚本暴露
  成网络 API、给模型或其他进程调用。临时目录在退出后回收。
- 不发送启动通知、不转其他输入，无自动关单。空答案或 UTF-8 超过
  8 KiB 拒绝；Polter 本身会修剪首尾空白，内部换行与 Unicode 原样保留。
  回执之前独占创建尝试标记；重复完成事件只回执一次，若 RPC 结果不明，
  不自动重试，以免重复。失败检查任务频道及 worker 存活期间的
  `$TMPDIR/polter-web-receipt-*/diagnostic.log`：只记录阶段、允许的字段名、
  固定错误原因，不记录正文/凭据。若 hook 未运行或 payload 缺字段，不能称已送达。
- 如果 worker 看不到派单记录或 CLI 不报告匹配 session，拒绝回执；
  不退回公共频道、不绕过 Polter 权限。实际 CLI hook 格式、provider
  与任务频道写入由真机验收确认。

## 离线验证

```sh
PYTHONDONTWRITEBYTECODE=1 python3 tools/web-agent/shim/test/test_codex_task_launch.py -v
```

测试仅用 fake RPC、fake completion、临时文件。不会调用真实 Codex、
Chrome、Polter 或已有通知命令。

旧版 notify 入口在 #3664 未收到回执（绑定目录无尝试标记，未能确定是
未调用还是提前过滤），因此使用已被 Polter 实测收到的 Stop 配合
UserPromptSubmit 绑定回合；重试需 fresh launch，不能复用旧绑定。
