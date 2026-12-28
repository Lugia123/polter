# Web Debugger P0 本机集成测试

在仓库根目录用 Python 3 标准库运行。macOS 使用后台优先级。

```sh
cd tools/web-debugger
taskpolicy -b nice -n 19 python3 -B test_integration.py -v
```

测试自行启动并关闭 `fixture/server.py` 的 FixtureServer。请保持回环地址 `127.0.0.1:18765` 空闲，端口占用时测试会报错退出。无需预先运行服务、安装扩展或注册宿主。日志及快照只写入临时目录，退出时自动清理。

## 测试链路

每个用例实际发起两次本机 `GET /save`，要求返回 HTTP 422 和唯一的 X-Request-Id 响应头，编号符合 `/^p0-[0-9]{1,12}$/`。测试核对响应体和 fixture 的 stdout JSONL，在第一次请求后保存单行快照。完整日志中的两条记录应有不同编号，状态均为 422，原因为 `quantity_missing`。

测试从第二次响应头取编号，模拟 MV3 发送 report。错误码 HTTP_422、一个按钮和断点命中均为模拟值。测试用当前 Python 解释器启动 `host/native_host.py --service-log <临时日志>` 子进程，通过 stdin 传入四字节本机字节序长度及 UTF-8 JSON。宿主 stderr 应恰有一行 JSONL，stdout 仅用于带长度前缀的 ACK。

| 用例 | 宿主 stderr 判据 | stdout 与退出码 |
| --- | --- | --- |
| 第二个编号查完整日志 | diagnostic 中编号一致，service.match 为 matched，状态 422，原因 quantity_missing | 单帧 ACK 含 v=1、ok=true 和原编号，退出 0 |
| 第二个编号查第一条快照 | service 仅含 match=missing，拒绝把第一条的原因归给第二条 | 仍回第二个编号的收件 ACK，退出 0 |
| 编号追加非法后缀 | rejected，原因 report_schema | 无 ACK，退出 1 |

三个用例全部通过时 unittest 应显示 `OK`。ACK 仅确认宿主接受报告，判断关联必须检查 stderr 的 service 字段。

## 覆盖边界

测试只访问本机回环 HTTP，直接调用宿主脚本。它不执行扩展、浏览器授权、Native Messaging 注册与来源检查、真实 DOM、截图、断点、F12 或撤权，也不验证 MCP。真机结果单独记录。参见[设计](../../docs/polter-web-debugger-design_CN.md)和[八项验收](../../docs/polter-web-debugger-development_CN.md)。
