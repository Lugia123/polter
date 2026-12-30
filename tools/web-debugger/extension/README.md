# Polter Web Debugger P0 扩展

扩展仅调试当前普通窗口中地址精确等于 `http://127.0.0.1:18765/` 的标签页。打开工具栏弹窗提供临时 `activeTab` 权限，用于确认标签页地址。必须再点击「授权并开始调试」才会附着调试器。每次授权只观察一次保存、发送一次报告。脚本只观察实验页面自带的 `debugger;`，在收到暂停事件时立即发出恢复命令，恢复成功后记录布尔值。

## 离线模拟

在隔离测试 账号、此扩展目录下执行。命令使用Node 22 或更高版本，模拟 Chrome API，无其他依赖。

```sh
taskpolicy -b nice -n 19 node --test --test-concurrency=1 --test-name-pattern='zz-nothing' extension.test.cjs
taskpolicy -b nice -n 19 node --test --test-concurrency=1 extension.test.cjs
```

以下命令各自在模拟环境内替换一条表达式，应退出 1 并命中对应断言。每条独立执行，便于核对失败位置。替换仅发生在测试加载的内存源码中。

| `P0_BREAK` | 应红的断言 |
| --- | --- |
| `scope` | 越界 URL 不能调用任何 CDP 命令 |
| `wire` | Native Messaging 信封中不存在截图字段 |
| `resume` | 暂停事件返回前已发出 `Debugger.resume` |
| `single` | 第二个保存请求抵达即撤权 |
| `cleanup` | 撤权时清除首个请求编号 |

```sh
P0_BREAK=scope taskpolicy -b nice -n 19 node --test --test-concurrency=1 --test-name-pattern='explicit grant' extension.test.cjs
P0_BREAK=wire taskpolicy -b nice -n 19 node --test --test-concurrency=1 --test-name-pattern='exact native protocol' extension.test.cjs
P0_BREAK=resume taskpolicy -b nice -n 19 node --test --test-concurrency=1 --test-name-pattern='pause resumes immediately' extension.test.cjs
P0_BREAK=single taskpolicy -b nice -n 19 node --test --test-concurrency=1 --test-name-pattern='second save revokes' extension.test.cjs
P0_BREAK=cleanup taskpolicy -b nice -n 19 node --test --test-concurrency=1 --test-name-pattern='second save wipes' extension.test.cjs
```

## 真机验收步骤

限另行授权后使用已备好的隔离普通 Chrome 118+ 实验环境，以及同目录的 fixture 和 host。当前离线模拟的覆盖范围是扩展和 API 模拟对象，Chrome 与宿主的实际联通需要按下列步骤验证。

1. 在实验首页手动点击 Chrome 工具栏的扩展图标。弹窗显示等待授权后，点击「授权并开始调试」。如果程序化打开弹窗时浏览器未提供标签页地址，按提示从工具栏手动打开。另用带查询、片段或不同主机的地址，核对弹窗提示打开实验首页，授权按钮不可用。
2. 关闭弹窗，在页面点击一次 **Save**。页面应显示 `HTTP 422 · p0-…` 并继续响应。重新打开弹窗，核对同一请求编号、`JS_ERROR` 和「断点已命中并恢复」。在 Chrome 中确认自动恢复及页面交互。
3. 点击「统计按钮」和「预览截图」，核对按钮数为 1，截图只在当前弹窗显示。点击「发送本机报告」，核对宿主确认同一请求编号，终端诊断匹配 fixture 的 JSONL `{requestId,status:422,reason:"quantity_missing"}`。宿主报文仅含 `v`、`type`、`requestId`、`errors`、`dom`、`breakpoint`，回执为 `{v:1,ok:true,requestId}`。
4. 点击「停止并撤销授权」，核对弹窗预览和观测数据清空，旧授权无法发送，后续报告须重新授权。刷新页面后另开一次会话，未发送报告前连续点击两次 **Save**，核对第二个请求一开始即撤销，首个请求的编号和证据随之清空。已交给宿主的消息可能已处理，撤权会丢弃它的迟到回执。
5. 关闭已开的 DevTools，刷新实验首页并重新授权。用 F12 打开 DevTools，核对浏览器触发 detach，弹窗显示调试器断开并清空证据，再次调试需关闭 DevTools 并重新授权。关页和导航也应解除会话。
