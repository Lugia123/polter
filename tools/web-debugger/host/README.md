# Web Debugger P0 Native Messaging 宿主

宿主只使用 Python 3.11+ 标准库。本实验的 Chrome MV3 客户端在用户授权后校验页面 `http://127.0.0.1:18765/`，从本机 `GET /save` 的 `X-Request-Id` 取编号，再调用 `sendNativeMessage('com.polter.web_debugger_p0', report)`。报告没有页面 URL 字段，页面约束由扩展执行。宿主核对启动时的精确扩展来源并校验报告结构。

```json
{"v":1,"type":"report","requestId":"p0-42","errors":[{"code":"HTTP_422"}],"dom":{"buttons":1},"breakpoint":true}
```

每次进程接收一个本机字节序的 4 字节无符号长度和对应的 UTF-8 JSON，正文上限 4096 字节。未知字段、重复键、无效类型、非法编号、未知错误码和截图字段都会导致退出码 1，拒绝原因写入 stderr。接受后 stdout 仅写同样格式的一帧 `{"v":1,"ok":true,"requestId":"p0-42"}`。离线输入必须在单帧后 EOF。Chrome 实时管道可等回执后才关闭，宿主拒绝已可读的尾随字节，回执后立即退出，迟到的字节不会被处理。

`--service-log` 由操作者在启动时指定本机 fixture 的 JSONL 文件。宿主最多读取 1 MiB，用 `requestId` 精确关联唯一一条 `{"requestId":"p0-42","status":422,"reason":"quantity_missing"}`。宿主只输出通过校验的报告字段、关联状态、允许的状态码 422 和原因 `quantity_missing`。其他原因统一显示为 `redacted`，记录附加字段及无法解析的行不进入诊断。`missing` 表示无同号记录，`ambiguous` 表示同号多条，`invalid` 表示唯一同号记录的状态不符合协议，`unavailable` 表示文件缺失、无法读取或超限。回执表示报告被接受，终端诊断中的 `service.match` 给出关联结果。

终端直接运行时从 stderr 读取诊断。Chrome 启动时模板将 stderr 追加到指定的诊断文件，可在终端执行 `tail -f /ABSOLUTE/PATH/TO/host-diagnostics.jsonl`。服务日志和诊断文件应是不同文件。

## 离线测试

在隔离测试 会话中，从可写的 `host/` 副本目录运行。测试通过子进程和临时 JSONL 模拟传输。若工作树对该账号只读，复制 `host/` 到测试账号可写的临时位置并比对源码哈希。

```sh
taskpolicy -b nice -n 19 python3 -B -m unittest -v -k zz-nothing test_native_host
taskpolicy -b nice -n 19 python3 -B -m unittest -v test_native_host
```

红灯验证在可丢弃的 `host/` 副本中运行。它只在临时宿主副本里解除尾随输入拒绝，然后重跑对应测试。预期失败于 `assert_rejected` 的退出码断言，测试观察到 0 而预期是 1。

```sh
taskpolicy -b nice -n 19 python3 -B - <<'PY'
from pathlib import Path
import tempfile
import unittest
import test_native_host as test

with tempfile.TemporaryDirectory(dir=Path.cwd()) as directory:
    source = test.HOST.read_text(encoding="utf-8")
    guard = 'raise InvalidFrame("trailing_input")'
    assert source.count(guard) == 1
    test.HOST = Path(directory) / "native_host.py"
    test.HOST.write_text(source.replace(guard, "pass"), encoding="utf-8")
    unittest.main(module=test, argv=["unittest", "-v", "-k", "test_rejects_trailing_frame"])
PY
```

## 手动注册模板（另行获准后）

本目录的 `.example` 文件是手工填写的模板。Chrome for Testing 131 已在临时回环权限对照中验证。若显式使用独立的 `--user-data-dir`，将清单放入该目录根下的 `NativeMessagingHosts/`，并核对加载后的扩展 ID。仅在临时 HOME 下创建默认产品目录的试验未收到回执。

1. 将 `launch-host.sh.example` 复制为启动器，填入本机 Python、宿主脚本、本机服务 JSONL 和诊断文件的绝对路径。用获准的隔离测试扩展 ID 替换来源占位符，再给启动器执行权限。诊断文件应放在测试账号私有目录。
2. 将 `com.polter.web_debugger_p0.json.example` 复制成 `com.polter.web_debugger_p0.json`，将 `path` 指向可执行启动器的绝对路径。`allowed_origins` 只列同一个精确扩展来源，保留末尾斜杠。
3. macOS 的 Google Chrome 用户级清单目录是 `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/`。仅在获准的隔离测试用户中手动放置清单。撤销时从该测试用户目录移除这份实验清单。
