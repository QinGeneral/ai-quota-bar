# AI 用量

在 macOS 菜单栏显示 Cursor、Grok Bot、Codex、Kimi、Qoder 和 Antigravity 的**剩余**额度。

![菜单栏中的剩余用量](docs/menubar.png)

点击菜单栏打开用量面板。右上角的「剩余 / 已用」会同时切换进度条和百分比，面板会记住上次的选择。鼠标停在额度行上可以同时核对两种比例。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/menu-dark.png">
  <img src="docs/menu.png" width="384" alt="用量面板，使用示例数据">
</picture>

菜单栏上的百分比始终表示剩余量。Cursor 的两个数字是「模型 · API」，Codex 的两个数字是「5 小时 · 7 天」。Kimi 有多个窗口时会一并列出。无论面板采用哪种显示方式，颜色都按剩余量判断，低于 40% 变橙色，低于 15% 变红色。

- 同一工具的多个窗口一起重置时，时间显示在工具名右侧。重置时间不同时，逐行显示。
- 面板底部可以立即刷新（⌘R）、打开设置（⌘,）或退出（⌘Q）。每 3 分钟自动刷新一次。
- 「设置」里的状态栏样式可选图标、文字或精简。精简模式为每个工具保留图标和最低剩余比例，跳过未包含额度的空套餐。点击面板仍能看到全部窗口。
- 在「设置」里可以连续开关多个工具，设置登录时打开。隐藏的工具不再参与后续用量查询。即使隐藏了全部工具，也能点击菜单栏的「用量」重新选择。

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

这会编译、跑本地检查、安装到 `~/Applications/QuotaBar.app`（在启动台里显示为「AI 用量」）并打开。应用只在菜单栏运行，不占用 Dock。

开发时可用 `./script/build_and_run.sh --verify` 重启到项目目录里的版本，展开面板并核对运行路径。安装目录里的副本会保留。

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
