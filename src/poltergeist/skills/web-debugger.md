---
name: web-debugger
version: 1
description: 帮用户检查、准备、更新或回退随 Polter 分发的 Chrome 扩展，并按授权切换插件。
---

# Polter Web Debugger 安装与更新

当用户请你安装、更新或检查 Polter Web Debugger 时，先运行随当前
Polter 分发的助手。路径相对于 Polter 终端已有的资源目录。使用 Python 3.8
或更新版的标准库。若解释器缺失，报告缺口并停在检查步骤。

macOS 和 Linux：

```sh
python3 -B "${POLTER_RESOURCES_DIR:?}/polter/plugins/web-debugger/setup/extension.py" check
```

Windows PowerShell：

```powershell
if (-not $env:POLTER_RESOURCES_DIR) { throw "找不到当前 Polter 的资源目录" }
py -3 -B (Join-Path $env:POLTER_RESOURCES_DIR 'polter/plugins/web-debugger/setup/extension.py') check
```

同一个助手接受 `prepare`、`update` 和 `rollback`。先执行对应命令查看计划，
向用户说明会写入的目录、目标版本和 Chrome 中需要的一步，得到授权后才加
`--apply`。安装和更新请优先使用当前 Polter 包里的副本。来自用户插件目录
的同名文件可能是用户自己的版本。

- `prepare_available`：先准备扩展。成功后请用户在 Chrome 的扩展程序页
  （`chrome://extensions`）启用开发者模式，选择「加载已解压的扩展程序」，
  选择结果中的 `extension_path`，并亲自确认。
- `update_available`：请用户先停止正在进行的网页检查。更新完成后，若此前
  已从该目录加载，请用户在 Chrome 扩展程序页重新加载 Polter Web Debugger。
  尚未加载时，按首次加载步骤操作。
- `up_to_date` 或 `installed_newer`：本地文件无需更新。询问用户 Chrome
  中是否已加载该目录。助手无法读取 Chrome 状态。
- `recovery_required`：先运行 `rollback` 查看保留副本及在途版本。获准后执行
  `rollback --apply`，再运行 `check`。如果返回 `prepare_available`
  且 `installed_version` 为空，重新执行准备流程，成功后请用户首次加载。
  如果检查结果已有 `installed_version`，再请用户按 Chrome 中的实际状态
  加载或重新加载扩展。
- `foreign_files`、`unsafe_path` 或 `same_version_different_files`：停止并报告
  对应路径或版本。保留用户文件。出现 `io_error` 时先重新检查，确认磁盘状态后
  再决定是否需要回退。

助手在固定的用户目录准备扩展文件。它不会启动 Chrome、改浏览器配置、
注册本机宿主或确认浏览器授权。它也不会写 Polter 插件设置。手动加载、
重载和移除由用户在 Chrome 中完成。

## Polter 插件设置

由总管先用 `plugin_list` 查询 `{"key":"web-debugger"}`。确认名称为
Polter Web Debugger、未标为遗留副本，且 events、calls、groups、exec 和
params 均为空、network 为 false。列表不提供来源路径，字段一致也不能证明
插件来自当前 Polter 包。来源不明时，先只读检查本机实际使用的用户插件目录
`<config>/polter/plugins/`，查看是否有名为 `web-debugger` 的目录，或其他
目录的 `plugin.json` 声明了同一 key。存在覆盖、无法判断来源或发现上述字段
异常时，先暂停启用。经用户授权并确认来源后，用 `plugin_configure` 传入
`{"key":"web-debugger","enabled":true}`。停用请用户在 Polter 的设置中操作。
保存时核心会重新核对来源。如果返回 `WebDebuggerSourceConflict`，请重新
检查用户插件目录和当前分发包，再刷新插件列表。
无需 `params`。插件随包默认关闭。开关只控制 Polter 内的插件是否启用。
安装引导仍可查看，Chrome 扩展及正在进行的检查不受开关影响。停止检查请用户点击
「停止检查」，移除扩展请用户在 Chrome 中操作。

当前分发的扩展检查用户选择的页面，显示检查期间观测到的错误数。
可用 `web_status` 查询当前派单会话的共享状态，用 `web_diagnose`
读取获准共享页面的累计错误数。两者都不接收身份或授权参数。
当前分发没有可信浏览器到 Polter 的报告链路，这两个入口会返回未授权。
安装助手的成功仅表示文件系统操作完成。Chrome 已加载、网页检查能运行
等结论须单独验证。
