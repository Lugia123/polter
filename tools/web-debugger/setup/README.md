# Web Debugger 安装接线验收

唯一实现为 `plugins/web-debugger/setup/extension.py`。随插件安装到
`$POLTER_RESOURCES_DIR/polter/plugins/web-debugger/setup/extension.py`。
打包同时将指南安装到 `$POLTER_RESOURCES_DIR/poltergeist/web-debugger.md`，
已安装版 AI 可以用 `skill_read(name="web-debugger")` 查阅。总管的操作步骤
和现有 `plugin_configure` 的参数见[随包指南](../../../src/poltergeist/skills/web-debugger.md)。

## 机器可读结果

`check`、`prepare`、`update` 和 `rollback` 默认只读。后三者接受
`--apply`。每次操作输出一行 JSON，`schema` 为 1。退出码为 0 时
`ok:true`，1 为操作拒绝或系统错误，2 为参数有误。`--help` 输出常规帮助。

| 字段 | 读法 |
| --- | --- |
| `command`、`apply` | 本次操作及是否明确应用 |
| `status`、`message` | 稳定状态码与可选错误详情 |
| `extension_path` | 固定目录，交给用户在 Chrome 中选择 |
| `bundled_version`、`installed_version` | 随包版本及磁盘版本，对不适用或未读到的值返回 null |
| `previous_version`、`pending_version`、`pending_operation` | 可回退版本、在途版本与操作，缺失时为 null |
| `changed` | 已完成磁盘变更。遇到中断或 I/O 错误后以新一次检查为准 |
| `chrome_state`、`chrome_step` | 浏览器状态固定为 `unknown`，下一步为 `load_unpacked`、`reload`、`load_or_reload` 或 null |

只读状态包括 `prepare_available`、`update_available`、`up_to_date`、
`installed_newer`、`resume_available` 和 `rollback_available`。应用成功后的变更状态包括
`prepared`、`updated`、`rolled_back`、`interrupted_update_cleared`。
拒绝码还包括 `invalid_bundle`、`foreign_files`、`unsafe_path`、`not_prepared`、
`update_required`、`no_backup`、`recovery_required`、
`same_version_different_files`、`busy` 和 `io_error`。

## 文件替换与恢复

- 安装位置固定为 macOS 的 `~/Library/Application Support/Polter/Web Debugger/chrome-extension`、
  Windows 的 `%LOCALAPPDATA%\Polter\Web Debugger\chrome-extension` 或 Linux 的
  `~/.local/share/Polter/Web Debugger/chrome-extension`。仅在 `--apply` 时创建目录。
- 先在同一文件系统暂存并验证，再发布整个目录。收据记录助手写入的内容，
  用来拒绝额外、缺失或改写的文件，以及链接和重解析点。收据是本地归属记录，
  信任来源是运行中的 Polter 安装包。
- macOS 和 Linux 更新使用目录交换，Windows 使用两次完整目录重命名，
  两次重命名之间加载路径可能暂时不存在。发布失败会尝试恢复原目录。
  更新先保存当前版本的完整备份，保留已有备份。进程中断后，事务记录允许重试
  原操作或撤回未完成的更新。备份按版本保存，回退选择比当前版本旧的最近一版。
  用户应停止检查后再更新，在文件准备好后手动确认加载。
- `rollback --apply` 可把上一版放回固定路径，也可清理尚未发布的在途版本。
  如果回退被拒绝，保留副本并将错误交总管处理。测试只用临时目录。

## 专席交接

验收专席从实际产物确认 `polter/plugins/SHIPPED` 含 `web-debugger`，
核对助手、两份清单、静态引导页、弹窗及其脚本都位于同一插件目录，
并通过安装版的 `skill_read` 取得指南。用实际产物中的助手做一次只读
`check`，记录磁盘路径、随包版本、退出码和构建提交。

执行 `taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-debugger/setup -k zz-nothing -v`
记录基线。用相同命令去掉 `-k zz-nothing` 跑安装助手用例。地板用临时副本
故意让 `owned` 忽略收据差异，看陌生或改写文件对应的断言先红，再恢复。
Chrome 手动加载、重载及启动和停止检查的读数另记。
