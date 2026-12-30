# Web Debugger 验证工具

Polter Web Debugger 0.1.0 的产品入口在 `plugins/web-debugger/`，随插件提供 `chrome-extension/`。请总管检查版本并在用户同意后准备安装或更新，由用户在 Chrome 确认。打开目标网页，点击扩展图标，选择“开始检查”或“停止检查”。插件页只提供静态引导。详见[产品要求](../../docs/polter-web-debugger-design_CN.md)与[分平台验收计划](../../docs/polter-web-debugger-development_CN.md)。

[产品扩展模拟测试](production-test/extension.test.cjs)和[安装助手测试](setup/test_extension_setup.py)与下列 P0 实验分开计数。参见[助手验收与恢复说明](setup/README.md)。macOS、Windows 安装产物中的技能发现、助手调用、同名插件覆盖保护、设置页展示及普通 Chrome 的手动加载、检查和撤权仍待专席验证。

本目录的 `extension/` 是 P0 实验扩展，不用于产品安装。实验宿主、测试页面和回放桥均不属于随包插件的依赖。下列结果不能证明产品已连通浏览器或总管。

## P0 本机集成测试

在仓库根目录用 Python 3 标准库运行。macOS 使用后台优先级。

```sh
cd tools/web-debugger
taskpolicy -b nice -n 19 python3 -B test_integration.py -v
```

测试自行启动并关闭 `fixture/server.py` 的 FixtureServer。请保持回环地址 `127.0.0.1:18765` 空闲，端口占用时测试会报错退出。无需预先运行服务、安装扩展或注册宿主。日志及快照只写入临时目录，退出时自动清理。

### 测试链路

每个用例实际发起两次本机 `GET /save`，要求返回 HTTP 422 和唯一的 X-Request-Id 响应头，编号符合 `/^p0-[0-9]{1,12}$/`。测试核对响应体和 fixture 的 stdout JSONL，在第一次请求后保存单行快照。完整日志中的两条记录应有不同编号，状态均为 422，原因为 `quantity_missing`。

测试从第二次响应头取编号，模拟 MV3 发送 report。错误码 HTTP_422、一个按钮和断点命中均为模拟值。测试用当前 Python 解释器启动 `host/native_host.py --service-log <临时日志>` 子进程，通过 stdin 传入四字节本机字节序长度及 UTF-8 JSON。宿主 stderr 应恰有一行 JSONL，stdout 仅用于带长度前缀的 ACK。

| 用例 | 宿主 stderr 判据 | stdout 与退出码 |
| --- | --- | --- |
| 第二个编号查完整日志 | diagnostic 中编号一致，service.match 为 matched，状态 422，原因 quantity_missing | 单帧 ACK 含 v=1、ok=true 和原编号，退出 0 |
| 第二个编号查第一条快照 | service 仅含 match=missing，拒绝把第一条的原因归给第二条 | 仍回第二个编号的收件 ACK，退出 0 |
| 编号追加非法后缀 | rejected，原因 report_schema | 无 ACK，退出 1 |

三个用例全部通过时 unittest 应显示 `OK`。ACK 仅确认宿主接受报告，判断关联必须检查 stderr 的 service 字段。

### 覆盖边界

测试只访问本机回环 HTTP，直接调用宿主脚本。它不执行扩展、浏览器授权、Native Messaging 注册与来源检查、真实 DOM、截图、断点、F12 或撤权，也不验证 MCP。真机结果单独记录。参见[设计](../../docs/polter-web-debugger-design_CN.md)和[八项验收](../../docs/polter-web-debugger-development_CN.md)。

## macOS 隔离开发包预检

在已有临时开发包和发布方输入时，从仓库根目录运行：

```sh
python3 -B tools/web-debugger/macos_dev_package_preflight.py \
  --policy /path/to/development.json --production-policy /path/to/approved-release.json \
  --header /path/to/polter-web-debugger-release.h --app /tmp/staging/PolterDev.app
```

开发 JSON 使用版本 1、五个 `signing_identifiers`、`launch_agent_label`、`app_mach_service` 和 `host_mach_service`，并提供 `development_team` 和 `identity_sha1`（40 位十六进制证书指纹）。五个角色是 `app`、`broker`、`count`、`debug`、`attach`。开发服务和角色标识均须与已批准的正式策略隔离。脚本不会生成这些输入。

共享开发头沿用发布头的宏名。每个角色的 requirement 采用以下形式，指纹使用大写。LaunchAgent plist 名称和 Mach 服务取自这份开发 JSON。

```text
anchor apple generic and identifier "<role id>" and certificate 1[field.1.2.840.113635.100.6.2.1] exists and certificate leaf[subject.OU] = "<development team>" and certificate leaf = H"<identity SHA-1>"
```

预检读取当前登录账号的有效 Apple Development 身份列表，并检查临时包的五个可执行文件、共享头和 LaunchAgent 布局。输出只含检查状态和缺项。退出 0 表示输入齐备。后续仍须另行验证私钥访问、证书 Team ID 和已签产物。
