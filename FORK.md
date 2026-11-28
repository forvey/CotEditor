# Forvey 定制版

此 fork 将编辑功能放在 CotEditor 本体中，不依赖额外 App、鼠标监听器、辅助功能权限或外部脚本。

开发交接、实现入口、历史踩坑、设计结论及验证边界见 [开发记录](docs/FORK_DEVELOPMENT.md)；后续修改遵循 [迭代约定](AGENTS.md)。正式工作目录为 `~/workspace/CotEditor`，远端为 `forvey/CotEditor`。

## 使用

- **⌥⌘L**：JSON / PostgreSQL 规范美化与压缩切换；**先规范美化、已规范时再压缩**，并按 token 保持光标位置。支持仅格式化选中区域；全文未选语法时按前缀自动识别并切换为对应语法高亮。往空白纯文本页签粘贴内容时，也会通过前 2–4 KB $O(1)$ 前缀嗅探自动切换 JSON / SQL 高亮。保留 SQL 大小写、字符串、注释、`${name}` 模板参数和 JSON 数字的原始拼写。JOIN 的 `ON` 条件单独成行，并比对应 JOIN 多缩进一级。压缩 SQL 时，每条顶层语句单独一行，修复 `.`、`::`、`func(`、`ARRAY[...]` 等处多余空格；不能安全转换时不替换文本，操作可一次撤销。
- 在显式列名的 `INSERT INTO … (columns) VALUES (…)` 中**双击字段或值**：仅在 SQL（或前几 KB 命中 `INSERT` 的纯文本）文档中触发，$O(1)$ 门控避免任意非 SQL 大文件卡顿。修复单字符列名/值偏右双击漏判；列数与值数不一致时按位置对齐前 `min(列数, 值数)` 项，并在气泡中明确标出缺失列或多出的值。单击或编辑即取消，保留原生双击选词与选区。
- 采用 macOS 原生 **`NSWindowTabGroup`** 与常显系统页签栏：打开文件、⌘N 和 ⌘T 向当前编辑器窗口末尾追加页签；拖动页签可实时插入或独立开窗对比并支持滚轮/溢出菜单与同名目录消歧；右侧 `＋` 常驻；⌘W 或页签 × 关闭页签，并保持每页签独立的自动换行与行号设置；关掉全应用最后一页则在原窗口补空白页。
- **页签右键菜单**支持：收藏／取消收藏、关闭页签、关闭其他页签、关闭右侧页签、将页签移到新窗口、复制路径、在访达中显示。
- 点击**任意编辑器窗口的红色关闭按钮或按 ⌘Q**，先后台增量备份全部窗口的页签与未保存草稿，再退出。**⌘S 才写入原文件**。
- 关闭页签后，可用**⇧⌘T**恢复最近关闭的 20 个页签，并检查文件查重避免打开同一文件两份实例；重启时若未保存草稿因原文件被外部修改或不可访问而脱离原文件，编辑器顶部会展示轻量非弹窗提示条。
- **文件 → 收藏文件**：收藏当前已保存的文件、打开收藏、移除收藏。未命名草稿须先保存才能收藏。使用 macOS 文件书签并在失效时自动刷新、关闭文档时释放安全访问句柄。
- 未命名草稿使用当前未占用的最小编号，关闭后的编号可再次使用；已有草稿名称随会话保存。

会话文件在应用自身 Application Support 下的 `com.forvey.CotEditor/Workspace`，采用轻量增量格式：`manifest.json` 和 `manifest.previous.json` 保存窗口布局与元数据，不再明文复制未修改磁盘文件的内容；未保存或未命名草稿正文按文档写入 `drafts/<UUID>-<rev>.txt`（兼容读取旧版 `session.json`）。备份以当前用户权限保存（目录 0700、文件 0600），未加密。

定制版 Bundle ID 为 `com.forvey.CotEditor`，与官方版的偏好设置和沙盒数据分开。源码提交不会替换机器上已安装的官方 CotEditor。

## 构建与验证

项目沿用上游 `main` 的 Xcode 27 项目格式（`project.xcproj`）及 Swift 6.3+ 要求，需要完整 Xcode；Command Line Tools 无法完成应用构建。请打开 `CotEditor.xcodeproj`，使用 CotEditor scheme。默认使用本地 ad-hoc 签名，不需要上游开发团队证书。

```sh
swift test --package-path Packages/CustomizationCore
xcodebuild test -scheme CotEditor CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= CODE_SIGN_ENTITLEMENTS_SUFFIX=-AdHoc -skipPackagePluginValidation
```

独立模块覆盖格式转换、SQL 词法与字段映射、备份损坏恢复、写入失败和收藏持久化。应用测试 `NativeEditorToolsTests` 覆盖格式化撤销、异步结果过期及页签切换后撤销。完整应用及这些应用测试必须在装有 Xcode 的环境运行；上游 CI 的 `xcode-27` runner 标签也需要可用的 runner。

2026-10-15 已在 macOS 27、Xcode 27.0（27A266a）、Apple Silicon 上完成验证：独立模块 8 项测试和 `NativeEditorToolsTests` 3 项应用测试全部通过。构建使用默认 SwiftPM 缓存目录；本机仍将 Command Line Tools 设为默认时，可在命令前加 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`。Release 版本可用 `xcodebuild build -scheme CotEditor -configuration Release -destination 'platform=macOS,arch=arm64' -skipPackageUpdates -skipPackagePluginValidation` 构建。

人工验收应使用临时文件：单文件时＋可见；连续打开文件只有一个编辑器窗口；格式化后撤销及切换页签后撤销；全屏双击字段/值显示气泡且文本不变；收藏后重启仍可打开；未保存草稿退出重启恢复；磁盘写入错误时退出被取消。

本机已用临时 SQL 验证格式化/压缩切换、SQL 分行、一次撤销、全屏双向气泡、紧凑气泡、整栏页签及左侧关闭按钮、收藏重启持久化、红色关闭退出与草稿恢复。磁盘写入失败由独立模块测试覆盖，尚未人工模拟应用退出时磁盘写满。

页签右键收藏更新已通过 Xcode Release 构建和独立模块 8 项测试；安装后实测非当前页签收藏/取消收藏、草稿收藏禁用提示、关闭“未命名 3”后复用编号 3、重启后名称保持。更新前后三个原有页签的 ID 和正文哈希一致。

## 第三方代码

SQL 格式化内置 [sql-formatter](https://github.com/sql-formatter-org/sql-formatter) 15.9.0 的浏览器 UMD 构建，使用 JavaScriptCore 执行，无需 Node.js。MIT 许可证随模块资源提供：`Packages/CustomizationCore/Sources/CustomizationCore/Resources/sql-formatter-LICENSE.txt`。JSON 通过保留原始 token 的验证和排版实现，避免浮点或大整数重编码。
