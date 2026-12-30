# Web Debugger 会话授权

在 `tools/web-debugger` 下可用 Python 标准库导入 `session`。
可信宿主为整个调试连接管理域保留一个 `Sessions` 实例，并在内部保存返回的代次和租约。
调用者身份取自已认证的 Polter 任务及终端连接。目标取自宿主核实的浏览器实例、页和
文档标识。宿主负责在用户授权前验证目标，在分发和接收结果时再次确认当前文档。

1. 用户确认后，宿主调用 `authorize(target=Target(browser, page, document), task=task_id)`。
   每个浏览器页只保留一个授权代次。导航开始、关页、用户停止或浏览器连接断开时，
   宿主调用 `revoke(generation)`，废止该代的全部租约。重新授权会创建新代次。
2. 宿主调用 `grant(generation, caller=Caller(task_id, terminal_id), access=Access.READ, ttl_ms=5000)`
   授予终端限时权限。同一任务可有多个读者和一个写者，写租约也允许读取。
   租约在单调时钟到达截止时刻即失效。终端断开时，宿主对该连接的每份租约调用
   `release(lease)`。释放及撤销可重试，旧句柄只影响其原授权。
3. 分发前调用 `check(lease, caller=caller, target=current_target, access=mode)`。
   宿主按操作类型指定 `mode`。异步结果带回原请求的租约、调用者和模式，交付前
   用当前确认的目标再查一次。若目标未知或抛出 `Denied`，立即拒绝请求或丢弃结果。
   宿主将检查与分发或交付放在同一个串行步骤中，并在换写者前完成旧写者的浏览器清理。

授权只存在于宿主进程内。模块负责许可检查和句柄失效。浏览器通信、订阅、结果缓存、
暂停和断点清理由后续接入负责，已发出的请求及已交付的结果由宿主处理。

## 单测

在 macOS 的 隔离测试 账号下，从仓库根目录运行以下命令。测试使用合成身份、
目标和单调时钟。

```sh
cd tools/web-debugger
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s session -p test_session.py -v
```
