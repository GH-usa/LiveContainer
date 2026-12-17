<div align="center">
  <img width="180" height="180" src="./Scripts/zc/art/icon-preview.png" alt="zContainer 图标">
  <h1><b>zContainer</b></h1>
  <p><i>在一个应用里运行 iOS 应用，无需真正安装。</i></p>
</div>

> **Jonny 维护说明**：本仓为 [Jonny-Zhou](https://github.com/Jonny-Zhou) 维护的 zContainer fork。中文说明由 Jonny-Zhou 整理翻译；项目原作者与上游归属见文末 Credits，许可证文件与版权声明保持原样。
> - Jonny's Apps 合并源：`https://raw.githubusercontent.com/Jonny-Zhou/Source/release/apps.json`
> - zContainer 独立源：`https://github.com/Jonny-Zhou/zContainer/releases/download/zc/apps.json`
> - zContainer+SideStore 二合一源：`https://github.com/Jonny-Zhou/zContainer/releases/download/zc-ss/apps.json`

zContainer 是 [LiveContainer](https://github.com/LiveContainer/LiveContainer) 3.8.11（提交 9108ae6）的修改版，自 2026 年 10 月 18 日起为 [Zeus](https://getzeus.app) 而改。它在自身内部运行应用，因此所有应用共享它的一个 App ID：用免费开发者账号，也能突破 3 个应用的限制、装更多应用。真正干活的是 LiveContainer，全部功劳归其作者（见 [Credits](#credits致谢)）。

> [!NOTE]
> zContainer 并非 LiveContainer 项目制作或支持。zContainer 的问题请反馈到 [zContainer 的 issues](https://github.com/Jonny-Zhou/zContainer/issues)，不要报给 LiveContainer。

## 安装

zContainer 分为独立版和内置 SideStore 的二合一版，两版同 bundle ID，任选其一安装：

- 独立版：把 Jonny's Apps 合并源（`https://raw.githubusercontent.com/Jonny-Zhou/Source/release/apps.json`）或 zContainer 独立源（`https://github.com/Jonny-Zhou/zContainer/releases/download/zc/apps.json`）添加到 AltStore Classic 或 SideStore 后安装。
- 二合一版：把 zContainer+SideStore 二合一源（`https://github.com/Jonny-Zhou/zContainer/releases/download/zc-ss/apps.json`）添加到 AltStore Classic 或 SideStore 后安装；内置 SideStore 负责签名与刷新，桌面图标默认在 Dock。

签名证书若随包内置，zContainer 启动时会自动导入，应用即可免 JIT 运行；用其他方式安装时，在设置里导入给它签名的证书。

系统要求：iOS 或 iPadOS 17 或更高版本。多任务需要应用扩展。

使用方法（安装应用、主屏幕快捷方式、多任务、JIT、插件、容器、隐藏应用）可参考 LiveContainer 的[文档](https://livecontainer.github.io/docs/intro)与 [FAQ](https://livecontainer.github.io/docs/faq)，同样适用于 zContainer。

## 与 LiveContainer 的区别

- zContainer 有自己的名称、图标、bundle ID（`app.reiko.zcontainer`）、URL scheme（`zcontainer`）和钥匙串组（`app.reiko.zcontainer.shared` 及 `.1` 到 `.127`），因此可以与 LiveContainer 并存安装。它的应用组以 bundle ID 命名。
- 会导入 Zeus 签名时内置的证书（`LiveContainer/LCZeusCertificate.m`）。
- 独立版不内置 SideStore；二合一版内置 SideStore（签名、刷新、开发者门户），桌面图标默认在 Dock。
- 可在 Linux 上构建（见[构建](#构建)）。
- 设置 > 关于 zContainer 中致谢 LiveContainer 及其作者、链接到本源码、展示许可证声明，并附 zContainer 许可证与每个内置开源项目许可证的全文。

内部名称（`LiveContainerShared`、`LiveContainerSwiftUI` 模块、`LC` 类与 `lc.` 字符串键）保持不变，以便 LiveContainer 的改动能干净地合并进来。

## 构建

在 Linux 上，无需 Xcode：

```sh
git submodule update --init --recursive
Scripts/zc/build.sh
```

构建产物为 `build/zc/zContainer.ipa`。构建所需条件与设置见 [Scripts/zc/README.md](Scripts/zc/README.md)。Xcode 工程也能构建：把 `xcconfigs/Global.xcconfig` 里的 `DEVELOPMENT_TEAM` 设为你的团队 ID。

图标绘制在 `Scripts/zc/art/AppIcon.svg`，`Scripts/zc/art/render-icon.sh` 会把它渲染进资源目录。

## 源码与许可证

zContainer 与 LiveContainer 一样，采用 [GNU Affero 通用公共许可证 v3.0](LICENSE)。完整源码（含构建脚本）位于 <https://github.com/Jonny-Zhou/zContainer>。本软件不提供任何担保。

## 工作原理

zContainer 原样运行 LiveContainer 的运行时。本节其余内容译自 LiveContainer 的 README。

### 项目结构
#### 主可执行文件
- LiveContainer 的核心。
- 包含搭建客体环境、加载客体应用的逻辑。
- 未选择应用时，加载 LiveContainerSwiftUI。

#### LiveContainerSwiftUI
- LiveContainerUI 的 SwiftUI 重写版（@hugeBlack）。
- 多语言文件 `Localizable.xcstrings` 在这里。想帮忙翻译 LiveContainer，请访问[我们的 Crowdin 项目](https://crowdin.com/project/livecontainer)。

#### MultitaskSupport
- 多任务功能的实现。
- 基于 [FrontBoardAppLauncher](https://github.com/khanhduytran0/FrontBoardAppLauncher)。

#### TweakLoader
- 一个简单的插件注入器，加载 CydiaSubstrate 并载入插件。
- 会注入到你在 LiveContainer 里安装的每个应用。

#### ZSign
- LiveContainer 内置的应用签名器。
- 最初由 [zhlynn](https://github.com/zhlynn/zsign) 制作。
- LiveContainer 使用 khcrysalis 修改的 [Feather](https://github.com/khcrysalis/Feather) 版 ZSign。
- 为满足 LiveContainer 的需求做过改动。

### 客体应用如何运行

#### 修补客体可执行文件
- 修补 `__PAGEZERO` 段：
  + 把 `vmaddr` 改为 `0xFFFFC000`（`0x100000000 - 0x4000`）
  + 把 `vmsize` 改为 `0x4000`
- 把 `MH_EXECUTE` 改为 `MH_DYLIB`。
- 注入一条加载命令，加载 `TweakLoader.dylib`。

#### 修补 `@executable_path`
- Hook `dyld4::APIs::_NSGetExecutablePath`
- 调用 `_NSGetExecutablePath`
- 替换 `config.process.mainExecutablePath`
  - 用 `dyld4::APIs` 实例（作为第一个参数传入）算出 `config.process.mainExecutablePath` 的地址
  - 用 `builtin_vm_protect` 或 TPRO 解锁让它可写
  - 把地址换成我们能控制的地址
- 把原来的 `dyld4::APIs::_NSGetExecutablePath` 放回去

> 旧方法
>- 用无效缓冲区指针调用 `_NSGetExecutablePath` -> SIGSEGV
>- 用一些[魔法操作](https://github.com/khanhduytran0/LiveContainer/blob/5ef1e6a/main.m#L74-L115)覆写 executable_path 的内容。

#### 修补 `NSBundle.mainBundle`
- 该属性被覆写为客体应用的 bundle。

#### 绕过库验证
- JIT 不是绕过代码签名的必需条件。无 JIT 模式下所有可执行文件都已签名，不涉及此项。
- 衍生自 [Restoring Dyld Memory Loading](https://blog.xpnsec.com/restoring-dyld-memory-loading)。

#### dlopen 可执行文件
- 用客体应用的可执行文件调用 `dlopen`
- TweakLoader 加载所选文件夹里的全部插件
- 找到入口点
- 跳转到入口点
- 客体应用的入口点调用 `UIApplicationMain`，像普通 iOS 应用一样启动。

#### 多账号支持与钥匙串半隔离
创建了 [128 个钥匙串访问组](./entitlements.xml)，LiveContainer 会把它们随机分配给同一应用的每个容器。因此你可以创建 128 个钥匙串访问组互不相同的容器。

### 限制
- 客体应用的 entitlements 不会应用到宿主应用。侧载应用只需要基础 entitlements，所以这不算大问题。
- 应用权限是全局生效的。
- 客体应用容器没有沙盒隔离，一个客体应用可以访问其他客体应用的数据。
- 不支持应用扩展：LiveContainer 处于沙盒中，SpringBoard 不知道 LiveContainer 里装了什么应用，而且扩展还会占用 App ID，所以无法注册。
- 多任务可以通过多个 LiveContainer 加多任务功能实现。iPadOS 的物理键盘输入问题我们已修复（https://github.com/LiveContainer/LiveContainer/issues/524），但 iPhone 镜像使用不同的检查方式，仍然会出问题（https://github.com/LiveContainer/LiveContainer/issues/793）。
- 远程推送通知无法工作。
- 查询自定义 URL scheme 可能不工作（?）

## Credits（致谢）

zContainer 因 LiveContainer 而存在，LiveContainer 由 [Duy Tran (khanhduytran0)](https://github.com/khanhduytran0)、[Huge_Black (hugeBlack)](https://github.com/hugeBlack) 与[其贡献者](https://github.com/LiveContainer/LiveContainer/graphs/contributors)制作。

LiveContainer 的致谢：
- [xpn 的博客：Restoring Dyld Memory Loading](https://blog.xpnsec.com/restoring-dyld-memory-loading)
- [LinusHenze 的 CFastFind](https://github.com/pinauten/PatchfinderUtils/blob/master/Sources/CFastFind/CFastFind.c)：[MIT 许可证](https://github.com/pinauten/PatchfinderUtils/blob/master/LICENSE)
- [litehook](https://github.com/opa334/litehook)：[MIT 许可证](https://github.com/opa334/litehook/blob/main/LICENSE)
- @haxi0 与 @m1337v：LiveContainer 图标
- @Vishram1123：最初的快捷方式实现
- @hugeBlack：SwiftUI 贡献
- @Staubgeborener：AltStore/SideStore 软件源自动更新
- @fkunn1326：应用隐藏改进
- @slds1：动态颜色功能
- @Vishram1123：iOS 26+ JIT 脚本支持
- @StephenDev0：AltStore 软件源支持

zContainer 还内置了以下项目，应用内附有各许可证全文（设置 > 关于 zContainer > 许可证，取自各项目的 `LICENSE` 文件或 `Resources/Licenses`）：
- [OpenSSL](https://www.openssl.org)：[Apache License 2.0](https://www.openssl.org/source/license.html)
- [ElleKit](https://github.com/evelyneee/ellekit) 的 CydiaSubstrate，作者 Évelyne Bélanger：BSD 许可证（其 `LICENSE` 位于 `Resources/Frameworks/CydiaSubstrate.framework`）
- zhlynn 的 [zsign](https://github.com/zhlynn/zsign)（LiveContainer 采用时为 BSD 3-Clause，2025 年起 MIT），使用 khcrysalis 的 [Feather](https://github.com/khcrysalis/Feather) 版本（GPL 3.0）
