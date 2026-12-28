# Web Debugger Host 快照到 MCP stdio

`host_bridge` 使用 Python 3.9+ 标准库和同级的 `session`、`mcp_bridge` 包。可信启动方为一个已授权的任务终端和浏览器文档启动一个进程。启动方提供独立快照、预期请求编号、任务号、终端标识、浏览器实例、页面、文档及 1 至 300000 毫秒的读租约。标识和预期请求编号由启动方从已验证的任务、目标和原请求确定。启动方独占快照和启动参数，只把 stdio 交给 MCP 客户端。

启动方将该次 Native Host stderr 的一条完整 `diagnostic` JSON 记录写入私有常规文件，写完关闭写端再启动。P0 测试记录中的外层 `host_event ` 是测试程序添加的前缀，离线回放先提取对应行并剥掉前缀。快照文件最多 8192 字节，严格限定一条记录。使用专用文件，避免把混合日志或持续写入的文件传给桥。通过 `--snapshot-fd` 启动时，传入偏移为 0 的可读常规文件 FD，编号至少为 3，桥读完就关闭该 FD。

从放有三个同级包的 `tools/web-debugger` 目录运行。下面的参数值是可信启动方预先确定的示例。

```sh
python3 -B -m host_bridge \
  --snapshot-file /private/path/diagnostic.jsonl --request-id p0-1 \
  --task 3909 --terminal terminal-id --browser browser-instance \
  --page page-id --document document-id --ttl-ms 5000 <<'EOF'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"replay","version":"1"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"web_diagnose","arguments":{}}}
EOF
```

`web_status` 和 `web_diagnose` 使用现有只读 `serve`。客户端可在租约内反复读取同一份快照。诊断只输出错误码、按钮数、断点标志和服务关联结果。CLI 从启动时给定的编号核对快照，再由 `serve` 校验原记录的完整结构和枚举。错号、额外记录及无效 JSON 会以状态码 2 退出，stdout 为空，stderr 仅有固定错误。工具参数由原桥校验，MCP 请求不能重绑启动参数。

CLI 的授权和租约属于当前进程。租约从加载快照后开始，`serve` 在分发和结果交付前检查时限，stdio 结束时回收授权。上游发现用户撤权、导航、关页或任务终端断开时，应停止桥进程并停止转发输出。仅移除文件无法撤销已载入的快照，已写出的数据无法收回。启动方负责阻止旧快照重启和清理快照文件。Polter 身份认证、导航联动、进程间撤权和实时订阅尚需接线。

## 离线验收

在隔离测试 账号下，从 `tools/web-debugger` 执行。可选的回放文件应只含一行以 `host_event ` 开头的诊断记录（其他日志行会被忽略）。未设置环境变量时跳过该项。Python 3.14 的空过滤基线应显示 0 项，退出码为 5。

```sh
# export POLTER_HOST_EVENT_CAPTURE=/path/to/capture.log
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s host_bridge -p test_host_bridge.py -v -k zz-nothing
```

通过进程内替换做红灯验证。第一条应红在错号退出码断言，第二条应红在 MCP 输出的 Host 请求号泄露断言。脚本直接读取本次被测桥源码，不修改工作树。

```sh
taskpolicy -b nice -n 19 python3 -B - <<'PY'
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

import mcp_bridge

sys.path.insert(0, "host_bridge")
from test_host_bridge import HostBridgeTest, bridge

runner = unittest.TextTestRunner(verbosity=2)
path = Path(bridge.__file__)
source = path.read_text(encoding="utf-8")
guard = ' or row.get("requestId") != args.request_id'
assert source.count(guard) == 1
exec(compile(source.replace(guard, ""), str(path), "exec"), vars(bridge))
wrong_id = runner.run(HostBridgeTest("test_wrong_request_id_is_rejected"))
exec(compile(source, str(path), "exec"), vars(bridge))

validate = mcp_bridge._snapshot
def leaking_snapshot(line):
    return dict(validate(line), raw=line.decode("utf-8"))

with patch.object(mcp_bridge, "_snapshot", leaking_snapshot):
    raw = runner.run(HostBridgeTest("test_preopened_fd_and_redaction"))

assert len(wrong_id.failures) == 1 and "0 != 2" in wrong_id.failures[0][1]
assert len(raw.failures) == 1 and "Host request ID escaped into MCP" in raw.failures[0][1]
PY
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s host_bridge -p test_host_bridge.py -v
```

真实样本测试只将现有捕获中一条 `host_event ` 记录的正文交给 CLI。期望看到 `HTTP_422`、`JS_ERROR`、一个按钮、命中断点，以及 `matched/422/quantity_missing`。结果不得携带 Host 的 `requestId`。该测试不启动 Chrome。
