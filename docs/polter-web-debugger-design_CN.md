# Polter Web Debugger 设计

[P0 运行入口](../tools/web-debugger/README.md) · [开发计划、离线结果与八项验收](polter-web-debugger-development_CN.md)

## 随包产品约定（0.1.0）

Polter Web Debugger 使用独立插件 `plugins/web-debugger/`，默认关闭。沿用 Web Agent 的随包分发方式，Chrome 扩展位于插件内的 `chrome-extension/`。两者版本均为 0.1.0。Web Agent 保留原有权限和入口。下述约定用于验收，验证进度见[开发计划](polter-web-debugger-development_CN.md)。

1. 插件关闭时也能查看安装引导。请总管检查版本、说明变更，经同意后准备本地文件。首次加载时，用户在 Chrome 选择总管准备好的文件夹。更新后，已从该目录加载的用户需亲自重新加载。无需手填路径、端口或标识。
2. 用户打开要检查的 HTTP(S) 网页，点击扩展图标，核对站点后选择“开始检查”。扩展只显示本次检查期间当前页观测到的脚本错误和未处理的异步拒绝总数。网页可能干预计数，结果仅供参考。扩展不向总管提交计数、页面正文、输入值、错误原文或调用栈。
3. 用户可点“停止检查”。导航、关页或断连时应撤销本轮授权，重新开始须再次确认。无法确认状态时提示用户下一步，不能把读取失败显示为零错误或已停止。

插件页只做静态引导，不推断 Chrome 是否已安装扩展或正在检查。弹窗只显示站点、状态、必要操作和停止入口，失败时用日常语言说明如何处理。两处均不展示实验控件、技术日志或开发参数。

启用插件、准备文件、Chrome 加载扩展和授权检查当前页是四个独立动作。总管确认随包来源并获得用户授权后可启用插件。遇到同名覆盖或来源不明时暂停启用。停用由用户在 Polter 设置中操作。停用不会停止 Chrome 检查或移除扩展。禁止静默改写浏览器配置、申请全站访问或在后台自动附加。下文的本机测试页、宿主上报、截图、断点和多终端协作分别属于实验或后续设计。

## macOS 可信引导候选（0.2.0 分享，待批准）

拟在签名发布包内嵌入一个按登录用户运行的 LaunchAgent 和签名引导程序。发布包的 `Contents/Library/LaunchAgents` 清单使用固定 `MachServices` 名称，按 App 和 Native Host 分设两条 XPC 控制通道。各通道验证对端的固定发布签名要求，App 和 Host 也分别验证引导程序。按系统提供的有效用户 ID 和审计会话隔离。服务名称、PID、普通签名有效性及客户端自报身份均不足以授信。

注册服务须先通过发布评审，再由用户在 Polter 原生界面明确发起，并按 macOS 要求在系统界面完成批准。候选注册接口为 `SMAppService.agent(plistName:)`。Chrome 的 Native Messaging 宿主注册及扩展权限另行确认。普通启动或插件禁用时不注册新服务，插件自动配置只处理插件设置，不触发系统登记、浏览器注册、授权提示或启用分享。未经批准不注册、不启用，用户撤销系统批准后拒绝新请求。

1. Chrome 用户选择分享当前文档。已认证的 Host 向控制通道提交限时选择请求。各运行中的 Polter 实例在各自监听代次内登记，控制面仅通知同一登录会话中的已认证实例有待选请求，通知不含文档 ID。用户在目标实例的原生界面明确接收，优先复用现有控制室确认界面作为入口。并发请求无法明确区分时拒绝。
2. 控制面将该 Host 请求与用户选中的仍存活实例绑定，只交付一次性连接信息及原始单调审批截止。Host 直接连接一次，选中 App 直接接受。两端分别在原 Unix socket 上验证运行中对端的 App 或 Host 签名，并核对本次引导与实际连接、监听代次的绑定。禁止扫描 socket、自动选实例、代建或转交数据 FD、失败后重连及借用终端凭据。
3. 双向验证和绑定完成后，Host 才能发送限长的顶层不透明文档 ID。选定实例内仍需确认实际授权候选。文档 ID 只用于连接内绑定。等待与兑换沿用同一原始审批截止，最多 30 秒，确认期间可取消且不阻塞 App 主线程。兑换成功后的累计错误计数租约最多 60 秒。导航、断连、到期或撤权立即关闭对应流并丢弃迟到确认。

**当前接通范围。** Native Host 的 `TrustedBootstrap` 入口仍未配置可信提供方，默认拒绝。已有 macOS `peer_signature.c` 验签门禁、Server 的受限连接分流与会话入口、App 的确认和撤权边界，以及根仓 0.2.0 的控制室候选确认。尚缺生产 LaunchAgent 与注册入口、受认证实例选择、两端原连接互认及 Server 所需可信会话代次来源。普通 Chrome 到所选实例的链路尚未接通，发行签名及 macOS 兼容性也待验证。

**发布方所需输入。** 审批固定 Mach 服务名、LaunchAgent label、包内路径、启停和显式注册策略。提供核准的 Developer ID Application Team ID、App/Host/引导程序各自的精确签名标识和固定验签要求，以及可离线核验的最终嵌套签名和公证产物。Chrome 注册还需 Web Debugger 专属 0.2.0 扩展的固定公钥、ID、权威来源及封存清单。若发布策略要求证明宿主由 Chrome 启动，另需可核验的系统来源证据。现有 bundle ID、开发签名参数和 Chrome 允许列表可用于产品配置，各自均不能代替相应的身份验证。

## P0 实验起点与决策

目标是让用户在已经打开的普通 Chrome 中选定一个本机测试页，让 Polter 的多个工作终端共同排查一条请求。保留浏览器进程和原用户目录，不开调试端口，不接触私人页面。

[插件](../plugins/web-agent/plugin.json)和 [MV3 扩展](../plugins/web-agent/chrome-extension/manifest.json)均为 0.4.2。插件默认关闭，扩展只声明 `nativeMessaging`。[探针](../plugins/web-agent/chrome-extension/src/probe.js)按需向 `com.polter.gemini_web.probe` 发送固定 version/status 请求，[宿主](../plugins/web-agent/native-host/src/main.zig)每个进程处理一帧后退出。已有 [Gemini 页面交接与 shim](web-agent-handover_CN.md) 的记录不能证明调试通道可用。

| 路线 | 接入与收益 | 需要验证的代价 |
| --- | --- | --- |
| 官方 Chrome DevTools MCP，Chrome 144+ 候选 | 用户在已开 Chrome 的远程调试设置中允许连接，预置本机 MCP 服务以 `--autoConnect` 请求批准。作为现成工具的对照组 | 核对实际版本和工具清单、授权是否覆盖整个浏览器、是否产生监听端口、断点能力和撤权。若会暴露其他页面或需要联网，停止实验 |
| 独立 MV3 扩展与 Native Messaging | 用户点击扩展选择当前页，扩展按 tabId 调用 `chrome.debugger.attach`，P0 用 `sendNativeMessage` 单次上报，长期评估 `connectNative` 长连接。可自行控制单页授权、断点和订阅 | debugger 权限本身很宽。需处理权限提示、宿主部署、服务工作线程中断、DevTools 抢占与消息大小 |
| 混合 | Polter 统一工具与授权层，按会话选择官方或扩展适配器，依据实测能力启用工具 | 两套目标标识与撤权语义需要映射。切换前释放旧连接并重新获批，禁止双重附加或自动降级到更宽权限 |

P0 选第二条，独立扩展 ID、宿主名、协议和测试目录。实验扩展只申请 debugger、nativeMessaging 和用户点击时识别当前页所需的 activeTab，禁止全站权限、常驻注入和自动附加。保留原探针的清单、白名单、打包及行为。官方路线只做对照设计。长期拟由 Web Agent 与调试器共用一个本机连接管理器，每个目标只有一个底层调试连接。按功能协商能力，分别授权、分别取消，普通网页操作不能继承调试权。旧探针继续独立兼容。

## P0 最小协议与授权范围

[扩展实现](../tools/web-debugger/extension/worker.js)每次授权只允许一次保存，最多尝试上报一次。检测到第二次保存请求即撤销授权，清空请求号、错误和断点状态，并尝试断开调试器。再次采集需重新授权。撤权不会取消网页自身的 HTTP 请求，也无法追回已发出的报告。此行为已静态复核，待真机验证。

实验文件仅放在 `tools/web-debugger/`，不改 Web Agent。唯一可附加的页面是 `http://127.0.0.1:18765/`，完整 URL 必须相同。其他端口、路径、查询、片段和 localhost 别名均拒绝。页面发起同源 `GET /save`，该端点是请求目标，不可作为附加页面。只从这次 422 响应的 `X-Request-Id` 取值，按 `/^p0-[0-9]{1,12}$/` 完整匹配。缺失或不合法时停止上报，不用 CDP 内部请求号或自造编号替代。

以响应头值 p0-17 为例，MV3 的一次调用如下。

```js
const requestId = "p0-17"
chrome.runtime.sendNativeMessage('com.polter.web_debugger_p0', {
  v: 1, type: 'report', requestId,
  errors: [{code: 'HTTP_422'}], dom: {buttons: 1}, breakpoint: true
})
```

宿主成功回执与后端终端 JSONL 日志分属两个通道。回执为 `{"v":1,"ok":true,"requestId":"p0-17"}`，仅确认收件。后端为同一次请求写一行 `{"requestId":"p0-17","status":422,"reason":"quantity_missing"}`。按编号比对两者即可定位这次失败。

错误码仅允许 `HTTP_422` 和 `JS_ERROR`。只报告按钮数与断点命中标志，不传异常原文、DOM 文本、调用栈、请求头或正文。截图仅在扩展本地预览，不传宿主、MCP 或日志。拒绝额外字段、未知版本及不匹配的回执。单次协议无订阅、写租约、远程命令或持续连接，不能凭回执推定调试成功。

## 官方对照的风险与资料

Chrome 144+ 的 `--autoConnect` 可能让服务接触整个已登录浏览器，目标选择错误会泄露其他标签内容。网页文本可能诱导工具执行写操作。仅在隔离的受控测试环境评估，核对浏览器授权范围、真实监听端口、服务版本与工具列表，禁止自动启动替代实例。无法限制范围或确认撤权就停止。

对照方案使用固定版本的本机预置服务，拟用 `--autoConnect --no-usage-statistics --no-performance-crux` 关闭使用统计与外部性能数据查询。本机缓存的 Chrome DevTools MCP 1.17.0 即使只查看 `--help`，也必须在进程启动前设置 `CHROME_DEVTOOLS_MCP_NO_UPDATE_CHECKS=1` 和 `CHROME_DEVTOOLS_MCP_NO_CONFIG_DISCOVERY=1`，分别禁用更新检查和配置发现。本次未运行 MCP 或其帮助命令。关闭统计不保证零外联，禁止运行时下载依赖、上传页面数据或通过远程模型处理测试内容。选项不受支持或无法确认离线时跳过对照并标记未测。

官方参考入口（链接未联网核验）包括 [Chrome DevTools MCP 与参数说明](https://github.com/ChromeDevTools/chrome-devtools-mcp)、[连接现有浏览器](https://developer.chrome.com/blog/chrome-devtools-mcp-debug-your-browser-session)、[chrome.debugger API](https://developer.chrome.com/docs/extensions/reference/api/debugger) 和 [Native Messaging](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging)。

## 四种模式与 MCP 接口草案（长期目标，P0 不提供）

默认关闭。总管按任务提出所需权限和期限，用户确认后生效。扩展保留目标、状态和停止入口，避免要求用户配置任务参数。下面是 Polter 拟提供的工具名，非官方服务已实现清单。每次升级权限均需用户确认。

| 模式 | 可做的事 | 工具与限制 |
| --- | --- | --- |
| 观察 | 读取授权后产生的 Console、Network 摘要、指定 DOM 节点及单次截图 | `web_console`、`web_network`、`web_dom`、`web_screenshot`。截图另行确认 |
| 操作 | 在受控页复现动作 | `web_click`、`web_fill`。仅写者可操作指定控件，禁止密码框、文件选择和跨站提交 |
| 调试 | 设置与移除源码断点，查看暂停位置、调用栈，单步或继续 | `web_breakpoint`、`web_stack`、`web_step`、`web_resume`。只向写者提供执行控制 |
| 联合定位 | 将已脱敏的请求与获准的后端终端日志关联 | `web_correlate`。需独立终端读权，只读限定时段的匹配行，无终端输入权 |

`web_status` 查看本人可见的授权和能力，`web_attach` 仅提出请求，`web_detach` 释放自己的订阅，用户可随时全局撤权。未实现能力返回 unsupported。工具不暴露任意 CDP、脚本求值、宿主命令或浏览器标签列表。

## 单写多读与故障处理（长期目标）

- 连接管理器用浏览器实例、tabId、文档标识和授权代次绑定会话。仅允许精确匹配的本机受控来源与页面，拒绝隐身页、浏览器内部页、子目标和跨源框架。导航开始即停止分发，换文档必须重新授权。无法确认目标时拒绝。
- 由 Polter 验证调用终端和任务身份。观察者各有只读游标，慢读者丢事件时返回缺口。每页原子授予一份限时写租约，竞争者收到 busy。转交时先清理旧写者的断点和暂停状态，废止旧租约，禁止重放在途写入。
- 数据离开扩展前按白名单提取。网络仅保留方法、路由模板、状态、耗时和合规关联号，丢弃查询、Cookie、Authorization、请求及响应正文。Console 和 DOM 只返回允许的字段，屏蔽表单值、令牌及个人信息。截图限受控区域，遮盖敏感区域，无法确认时拒绝。终端侧独立脱敏。内存缓存限量限时，审计只留动作、时间、匿名会话号和结果。网页文本视作不可信数据。
- 用户停止、到期、关页、宿主掉线或工作线程重启时立即失效授权，停止订阅、拒绝旧代次回包，清除缓存、截图和租约。仍持有连接时尽力移除断点、恢复本方暂停并 detach。清理失败显示状态未知，提示用户检查页面。已交付给读者的数据无法追回。
- F12 打开 DevTools 时监听 `chrome.debugger.onDetach` 及命令失败，记录实际原因。若被抢占，进入已断开状态，按撤权清理，禁止循环重连或操控 DevTools 的暂停。关闭 DevTools 后用户主动确认原页，建立新代次并重新订阅。若能共存，明确记录平台差异，另测手动断开。

## 联合定位扩展示例（P2 目标，合成，未测）

前端点击“保存”，本机测试服务返回 422，响应头 X-Request-ID 为 p0-17。Network 记录 GET /save，Console 记录保存失败，DOM 显示错误提示。后端终端在同一时间窗出现 p0-17、422、quantity_missing。用同一关联号排除同时发生的 p0-18，再在提交函数断点检查允许的布尔字段 hasQuantity。若为 false，优先检查表单到请求的映射。修复后用新编号复测 200 和成功提示。缺号、重复或时间冲突时报告无法唯一定位，不能凭时间猜测。
