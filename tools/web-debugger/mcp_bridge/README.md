# Web Debugger MCP stdio

这个入口用 Python 3.9+ 标准库和同级的 `session/` 包读取一次预绑定的合成诊断快照。每条连接可在租约有效期内重复读取这份快照。入口离线运行，数据来自已生成的快照，无法访问浏览器、网络、日志文件或账号资料。

## 合成演示

从 `tools/web-debugger` 运行以下示例。命令也可以作为 MCP 客户端的 stdio 启动命令。演示使用内置快照和五分钟的进程内读租约。

```sh
python3 -B -m mcp_bridge --demo <<'EOF'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"demo","version":"1"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"web_status"}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"web_diagnose","arguments":{}}}
EOF
```

stdout 每行是一条 UTF-8 JSON-RPC 响应。`web_status` 返回 `{"state":"available"}`，`web_diagnose` 返回脱敏后的错误码、按钮数量、断点标志和服务关联结果。两项工具均使用 MCP 文本内容承载 JSON；参数必须省略或为空对象。过期、撤销或调用者与目标不匹配时，客户端收到 `isError: true`，响应正文只含固定错误文案。

## 可信宿主接入

宿主在打开连接前绑定已认证的 `Caller`、已确认的 `Target`、其 `Sessions` 实例和既有租约，并提供来自合成 P0 样本的一条 Native Host stderr `diagnostic` JSON 记录。保持授权状态和桥接在同一进程，由宿主串行化租约撤销和数据交付。

```python
from mcp_bridge import serve

serve(stdin, stdout, snapshot=diagnostic_line, sessions=sessions,
      lease=lease, caller=caller, target=target)
```

`stdin` 和 `stdout` 是二进制流，`snapshot` 是宿主已取得的字节串。桥接校验完整记录的字段、类型和固定枚举，并省略输出中的请求 ID。校验失败在开始服务前抛出固定的 `ValueError`。单条快照及单行 MCP 输入各限 8192 字节；MCP 消息超长则返回错误并结束连接。stdio 请求无法选择文件、身份、目标、快照或权限。

## 单测

在 macOS 的 隔离测试 账号下，从已放好两个同级包的 `tools/web-debugger` 运行。

```sh
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s mcp_bridge -p test_bridge.py -v
```

地板可在验证副本中将交付前的第二次 `sessions.check` 改为无操作。`test_rejects_wrong_binding_revoked_and_expired_lease` 中模拟交付前到期的两个子例应红在 `assertTrue(response["result"]["isError"])`。恢复守卫后再跑同一条命令。
