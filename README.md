# AI 用量

在 macOS 菜单栏显示 Cursor、Grok Bot、Codex、Kimi、Qoder 和 Antigravity 的**剩余**额度。

![菜单栏中的剩余用量](docs/menubar.png)

点开后可以看到每个窗口的消耗进度条、已用与剩余比例以及重置时间：

![用量菜单](docs/menu.png)

菜单栏上的百分比是还剩多少。Cursor 的两个数字是「模型 · API」，Codex 的两个数字是「5 小时 · 7 天」。Kimi 有多个窗口时会一并列出。低于 40% 会变橙色，低于 15% 会变红色。点击菜单可以看到重置时间，可以在「显示工具」子菜单里单独显示或隐藏某个工具（比如隐藏 Kimi；隐藏后不会再读取其本地登录或请求用量接口），也可以在「状态栏样式」里切换使用各工具官方图标还是文字名称。

数据来自这台 Mac 上已经登录的账号，不会另外保存 token：

- Cursor、Grok Bot：读取 Cursor 本地登录，再查询各自的用量。Grok Bot 用的是它自己的每周额度，和 Cursor 的月度额度分开。
- Codex：读取 `~/.codex/auth.json`，再查询 Codex 的额度窗口。
- Kimi：优先用还没过期的 Kimi Code 登录；否则用 Kimi 桌面版已经保存的密钥。赠送额度另外读桌面版里还没过期的网页登录，Kimi 开着才会更新。不会刷新或改写这些登录。
- Qoder：优先读 Qoder CN 已经保存的登录，再查询套餐额度、资源包和专属资源包。没有 Qoder CN 登录时，改读 Qoder IDE。百分比是剩余。没有包含额度时显示 0%。不会刷新或改写这些登录。
- Antigravity：调用本机 `agy usage --json` 读取各模型组的 5 小时和每周剩余额度（自动跳过已停用窗口）。按 `ANTIGRAVITY_CLI_PATH`、`~/.local/bin/agy`、`PATH` 顺序查找 CLI。

第一次打开时，系统会询问是否允许读取钥匙串里的「Cursor Safe Storage」。用 Qoder CN 时还会询问「Qoder CN App Safe Storage」。选**始终允许**，之后刷新就不会再弹窗。

```bash
make install
```

这会编译、跑本地检查、安装到 `~/Applications/QuotaBar.app`（在启动台里显示为「AI 用量」）并打开。菜单里可以勾选「登录时打开」。

本机编译使用钥匙串里已有的 Apple Development 证书签名，重新编译后不用再输入钥匙串密码。没有这张证书时才退回临时签名。换证书后的第一次刷新仍会问一次，选**始终允许**即可。

每次 push 到 GitHub 都会在 Actions 里构建 App。打开该次运行，下载名为 `QuotaBar-macos` 的 zip。产物只做了本机临时签名，第一次打开若被系统拦住，在终端执行：

```bash
xattr -cr QuotaBar.app
open QuotaBar.app
```

只在终端看一次当前数字（默认只查询已显示的工具，加 `--all` 可查询全部）：

```bash
make
./QuotaBar.app/Contents/MacOS/QuotaBar --once
```

这些用量接口没有公开稳定契约，服务端改字段时菜单会显示读取失败，而不会把空数据当成 0%。
