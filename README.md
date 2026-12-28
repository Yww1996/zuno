<div align="center">

<img src="assets/readme/icon.png" alt="Zuno" width="96">

# Zuno

macOS 原生归档工具 · 原 peazip-macos 项目的延续

<br>

![macOS 15+](https://img.shields.io/badge/macOS-15%2B-1B2534?style=flat-square)
![Swift 6](https://img.shields.io/badge/Swift-6.4-2C7BEA?style=flat-square)
![version 0.63](https://img.shields.io/badge/version-0.63-0B4FC0?style=flat-square)
![license MIT](https://img.shields.io/badge/license-MIT-4C8C4A?style=flat-square)

</div>

---

> 界面改动前请先读 [DESIGN.md](DESIGN.md) —— 字号、间距、颜色语义与交互约定都在里面，
> 规范本身要改必须单独提交并说明理由。

## 这是什么

**Zuno** 是此前 **peazip-macos（PeaZip 原生前端）** 的更名延续，保留原有代码历史与上游来源。界面用 SwiftUI 从头写，压缩解压交给**随包分发的 7-Zip 26.02 引擎**，装好后就是 `/Applications/Zuno.app`，可独立安装使用。

不是套壳、不是脚本集合：文件浏览、压缩包内导航、包内增删、访达右键服务、设置窗口、引擎自更新都是原生控件实现，并且**自带引擎** —— 不依赖系统里装过什么压缩软件。

## 为什么要重写界面

原版有两个绕不过去的毛病：

| 问题 | 原因 |
|---|---|
| **整个界面发糊** | LCL 把每个主题图标强制标准化成 16px，在 2 倍视网膜屏上被放大 —— 素材多清楚都没用 |
| **界面不是 macOS 的样子** | 自绘控件、自绘标签页，跟 Big Sur 之后的设计语言无关 |

这个版本用原生控件 + 全矢量 SF Symbols 从根上解决，不跟位图打交道。

## 功能

| | 说明 |
|---|---|
| **压缩包内浏览** | 双击压缩包**进包看内容**（不再直接解压）；面包屑逐层进入，7z 的扁平列表被折叠成文件夹，大小按含子项聚合 |
| **包内直接增删** | 不解压就能往包里加文件、删文件。ZIP / 7z / TAR 可写；**RAR 明确只读**并给出中文提示，而不是静默失败 |
| **快速查看** | 选中一个文件按空格，或右键选择“快速查看”。预览时按 ↑ 或 ↓ 切换文件。包内文件按需提取，关闭后清理预览副本。支持的格式取决于 macOS 和已安装的快速查看扩展 |
| **图片预览** | 主界面右侧预览选中的本地图片或压缩包内图片，显示像素尺寸与文件信息；可用工具栏按钮或 ⌥⌘P 收起/展开。多帧图片显示静态预览 |
| **中文 ZIP 兼容** | Windows 中文编码 ZIP 在创建文件前正确解码名称，避免乱码和名称过长导致的解压失败；适用于主界面、拖出文件和访达后台解压 |
| **拖拽** | 直接拖动文件名或图标到桌面 / 访达即可解压，支持多选和完整文件夹；双击仍可进入文件夹。使用 macOS 文件承诺机制，松开后提取并交付，保留中文文件名与子目录；拖进窗口 = 加入当前包 |
| **访达右键服务** | 压缩为 ZIP、压缩为 7z、解压到当前文件夹、解压到新文件夹、解压到桌面、测试压缩包完整性，共 6 项。三个解压入口均后台执行。解压到当前文件夹时保留包内目录结构，不额外套一层文件夹，同名项目自动编号 |
| **受保护位置自动处理** | 微信 / QQ 等应用文件夹系统禁止写入 —— 自动改到 `~/Downloads` 并说明原因，而不是抛一个 `status=2` |
| **排除规则** | macOS 垃圾文件、隐藏文件（默认开）、Windows 冗余文件、自定义通配符 |
| **加密压缩** | 创建 ZIP 或 7z 时开启 AES-256 加密并确认密码。ZIP 密码限 99 个可打印 ASCII 字符，文件名可见。7z 支持中文密码（最多 256 个 UTF-8 字节），可勾选隐藏包内文件名 |
| **密码解压** | 加密包按需弹出密码框。浏览期间仅在内存中复用当前包的密码，退出该包即清除。批量解压时取消密码输入仅跳过当前包 |
| **批量及智能解压** | 多选压缩包时分别创建文件夹。整包解压到新文件夹时，若唯一的顶层目录与目标同名则只保留一层。右键“解压到…”可指定目录 |
| **文件浏览** | 工具栏的解压菜单可选择目标位置，更多操作菜单提供反转排序、刷新和文件管理功能。搜索结果突出显示匹配文字，长文件名保留后缀 |
| **解压进度** | 主窗口显示当前文件和解压进度。采样充分后显示当前任务的预计剩余时间，保存时单独提示 |
| **任务管理** | 主窗口任务依次执行，可单独取消当前任务或清空等待队列。新建压缩包、主窗口常规解压、转换和完整性测试可在保存前取消。直接编辑原包、拖出、覆写删除和后台解压不支持中断 |
| **同名保护** | 新建压缩包、转换和主窗口解压自动编号。解压到当前目录时，同名顶层文件夹也会单独编号 |
| **引擎自更新** | 对照 PeaZip 官方发布项的 SHA-256 校验镜像，在副本中测试引擎并验证签名，成功后再切换 |
| **应用自动更新** | 从本仓库 GitHub Releases 获取新版，通过 Sparkle 校验签名、下载并安装；设置 → 通用可关闭自动检查，Zuno 菜单可手动检查 |
| **完整中文界面** | 包括标准菜单栏在内，`CFBundleDevelopmentRegion` + `.lproj` 落地 |
| 其他 | 安全删除（确认后覆写单链接普通文件）、格式转换（7z 转 ZIP，其他格式转 7z）、完整性测试、搜索、排序、隐藏文件开关 |

## 安装

也可在 [Releases](https://github.com/Yww1996/zuno/releases/latest) 下载 ZIP，解压后把 `Zuno.app` 放入“应用程序”。0.44 及以后版本可通过软件内“检查应用更新…”升级；更早版本请手动下载。默认自动检查，安装前征求确认；归档或引擎更新期间会等待任务结束再重启。

更名兼容说明见 [MIGRATION.md](MIGRATION.md)。旧版本自动更新后，外层文件名可能仍为 `PeaZip.app`，界面与服务名称会显示 Zuno。

以下为从源码安装：

需要 macOS 15+ 与 Swift 6 工具链。

```bash
git clone https://github.com/Yww1996/zuno.git
cd zuno
./package.sh     # 构建 release → 组装 build/Zuno-dev.app → 签名 → 启动并验证窗口
./install.sh     # 安装到 /Applications/Zuno.app（备份同一应用的旧安装，保留上游 PeaZip）
```

两个脚本都会先 `swift build`，并在打包后**比对 md5**。安装脚本还会自动核验：内置引擎可执行、指向的是内置副本而不是系统里别的 PeaZip、归档往返自测通过。

## 架构

<img src="assets/readme/architecture.png" alt="SwiftUI 界面 → ArchiveEngine → 内置 7-Zip 引擎" width="100%">

界面只描述意图。所有归档操作都在后台线程拼参数调引擎，主线程只收结果 —— 视图体里**绝不做磁盘 I/O**，否则 `~/Desktop`、`~/Documents` 被 TCC 拦下会阻塞主线程，窗口永远不出现。

## 目录

```
Package.swift              构建配置（macOS 15+ 字符串版本，见下）
Sources/PeaZip27/
  PeaZip27App.swift        入口、菜单、Finder 服务、无头自检入口
  AppModel.swift           状态：浏览、面包屑、包内导航、服务处理
  ContentView.swift        界面：侧栏 + 原生 Table + 面包屑 + 工具栏
  ArchiveEngine.swift      7z 封装：打包/解压/列目录/包内浏览/安全删除
  SettingsView.swift       设置窗口 6 个标签页
  EngineUpdater.swift      引擎版本检查与自更新
  AppUpdater.swift         Sparkle 应用自动更新、任务结束后重启
assets/
  AppIcon.icns             应用图标（画布 1024，主体 824，四边留白 100）
  ArchIcon.icns            压缩包文档图标
  readme/                  README 用的横幅与架构图
  engine/                  内置 7-Zip 引擎（来自 PeaZip 发布版，勿删）
tools/                     无头验证工具（窗口检查、图标导出、服务触发、类型注册）
*.sh                       各类验证脚本
```

## 无头自检

不点界面也能验证，适合改完代码自己跑一遍：

```bash
APP=/Applications/Zuno.app/Contents/MacOS/Zuno

$APP --selftest              # 引擎可用性：打包 → 测试 → 列表 → 解压 → 逐字节比对
$APP --list <压缩包>         # 解析压缩包、显示根目录、逐层下钻
$APP --extract-test <压缩包> # 解压落点判断：可写就就地，不可写就改道
$APP --edit-test <压缩包>    # 包内增删往返（含 RAR 只读的拒绝路径）
$APP --engine-check          # 检查引擎更新（不下载）
```

其余脚本：`standalone_test.sh`（把原版挪走验证真正独立）、`finder_zip_test.sh`（访达双击 → 进包）、
`extract_fallback_test.sh`（可写/不可写两种落点对照）、`exclude_test.sh`（排除规则三档对照）、
`settings_test.sh`（设置是否真的改变行为）、`window_launch_test.sh`（冷启动必有窗口且存活）。

## 开发时踩过的坑

<details>
<summary>点开：这些坑都真实踩过，改相关代码前值得先看一眼</summary>

- **部署目标写 `"15.0"` 字符串**：`Scene.defaultLaunchBehavior(.presented)` 需要它，而 `PackageDescription 5.9` 没有 `.v15`。别为此把 swift-tools-version 抬到 6.0（会把语言模式切成 Swift 6）。
- **`NSPortName` 必须等于 `CFBundleName`**，否则访达服务静默不出现。
- **手动组装的 bundle 必须声明 `CFBundleDevelopmentRegion`**，否则标准菜单用英文渲染而自己的文案是中文。
- **视图体里绝不做磁盘 I/O**（见架构一节）。
- **`deletingLastPathComponent()` 对目录 URL 不缩短路径**，用它拼面包屑会死循环 → 用 `pathComponents`。
- **`7z l -slt` 的时间戳带小数秒**，用 `yyyy-MM-dd HH:mm:ss` 解析会静默返回 nil，整列日期空白。
- **包内条目不能用合成 URL 冒充真文件**：包内一个 `x.zip` 会被当成真压缩包，然后拿不存在的路径去喂 7z。
- **进包后要让在飞的目录扫描作废**，否则它晚一步返回会把包内列表覆盖成文件夹内容。
- **`.onDrag` 挂在整格单元格上会吃掉双击**：单元格成为拖拽目标后 `primaryAction` 不再触发，表现为"双击没反应"。把拖拽源缩到图标上。
- **窗口可能被恢复到已不存在的空间**：窗口对象存在、`isVisible` 为真，但窗口服务器里根本没有它。启动后需要重新摆位并 `orderFrontRegardless`。
- **包装第三方引擎时记来源发布版的 tag**，不是引擎自己的版本号 —— PeaZip `11.2.0` 里的 7-Zip 是 `26.02`，两个数字毫无关系。

</details>

## 许可证与致谢

本仓库的**界面代码**以 [MIT](LICENSE) 发布。

内置的 7-Zip 引擎二进制来自 [PeaZip](https://github.com/peazip/PeaZip)（LGPLv3）发布版，
其版权归原作者 Igor Pavlov / PeaZip 项目所有，遵循其各自许可证（7-Zip 为 LGPL，
含 unRAR 限制条款）。本项目与 PeaZip 上游**没有隶属关系**，也未获得其背书；
上游功能与本地新增功能请以本 README 的说明为准。

## 隐私

仓库内不含真实项目名、姓名或业务数据，示例一律用占位名。
提交作者统一 `Yww <yww1996@users.noreply.github.com>`。

---

<div align="center">

**当前版本 `0.63`**

</div>

## 图片预览验证

```bash
PATH="$PWD/assets/engine/7z:$PATH" swift test
```

覆盖本地大图缩放、EXIF 旋转、多帧 GIF、压缩包内中文路径、损坏文件、路径校验与取消读取。
