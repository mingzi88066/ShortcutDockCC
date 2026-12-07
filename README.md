# Shortcut Dock CC

控制中心里的「快捷指令面板」——点一下磁贴，弹出一张面板，网格列出你所有的快捷指令，点哪个就跑哪个。

- 形态：**越狱插件**（CCSupport 的 Control Center bundle），rootless
- 依赖：`com.opa334.ccsupport`，iOS 15 及以上
- 产物：`.deb`（Sileo / Zebra 安装），不是 App Store 的 ipa

## 这个版本做了什么

最初的做法是用 `presentViewController:` 弹面板。控制中心本身就是一张 cover sheet，从非第一方 bundle 往它上面 present，在 iOS 16/17 上经常**静默失败**：不报错、不崩溃，就是没反应。

1.0.1 起又发现第二个坑：面板放在 `windowLevel = 100000` 的自建 window 里，而控制中心自己的 window 层远高于这个值 —— 面板其实弹出来了，只是被控制中心盖住，看起来就是「点了没反应」。

现在（1.1.0）：

1. **面板按当前最上层 window 的层号 + 100 开窗**。控制中心打开时最上层的 window 属于控制中心，面板就在它上面；控制中心收起时就在主屏上。不会被任何 window 盖住。
2. **磁贴有两条点击路径**：`CCUIToggleModule -setSelected:` 回调，以及磁贴内容里一个真实的 `UIButton`。任一条通就能开面板。
3. 共享的数据库读不到时不再「空面板」：设置页里有**手动名单**，一行一个快捷指令名字，面板会把它和数据库读到的名字合并去重。


## 安装

1. 越狱环境（Dopamine / RootHide 等 rootless）并已装 CCSupport
2. Sileo / Zebra 安装 `shortcutdock-cc` 的 deb（装完会自动 respring）
3. 设置 → 控制中心 → **移除旧的「快捷指令面板」再重新添加**
4. 点磁贴

## 设置页

设置 → 控制中心 → 「快捷指令面板」右侧 `>`：

- **显示快捷指令名称**：面板里气泡下面要不要显示名字
- **点按震动反馈**
- **快捷指令名字**：手动名单，一行一个（逗号也行）。名字要和「快捷指令」App 里显示的一致
- **预览面板**：不离开设置就能看面板长什么样
- 重新读取 / 打开「快捷指令」App

偏好存在 `com.shortcutdock.cc` 这个域里，插件用 `CFPreferences` 读同一份，不需要重启。

## 原理

- **列表**：只读打开 `/var/mobile/Library/Shortcuts/Shortcuts.sqlite`，先找 `*SHORTCUT*` 表、再退到 `*WORKFLOW*` 表，只认有 `ZNAME` 列的表；有 `ZTOMBSTONE` 列时过滤已删除项。路径不存在时再扫 AppGroup 容器。**设置进程是沙盒里的，通常读不到这个库**，所以设置页的手动名单是主要来源，两者按名字合并去重。
- **运行**：`shortcuts://run-shortcut?name=<名字>`，优先 `CCUIContentModuleContext -openURL:completionHandler:`（顺带收起控制中心），失败退到 `UIApplication`，再退到 `LSApplicationWorkspace`。
- **面板**：自建 `UIWindow`，层号取当前拥有最上层 window 的那个 scene 的最高层 + 100，关闭时把 window 隐藏并释放。
- **设置页**：`SDRootListController` 是**编译进 bundle 的真实 `PSListController` 子类**（`Info.plist` 的 `CCSPreferencesRootListController` 指着它），CCSupport 在设置进程里 `[bundle load]` 之后按名字就能拿到。`PSListController`/`PSSpecifier` 的声明是**弱引用**（`weak_import`）：控制中心进程里就算没有 Preferences 框架，bundle 照样能加载。


## 排错

```sh
oslog | grep ShortcutDockCC
```

| 日志 | 含义 |
| --- | --- |
| 没有 `bundle loaded` | bundle 没被 SpringBoard 加载，检查 CCSupport 和安装路径 |
| 有 `bundle loaded`，无 `tile controller ready` | 模块实例没创建，`NSPrincipalClass` 没对上 |
| 点磁贴无 `toggle callback` 也无 `tile button tapped` | 触摸完全没到我们这里，磁贴被 CC 容器接管 |
| 有 `tile button tapped`，无 `panel in private window` | 拿不到 window scene |
| 有 `panel in private window` 但看不到面板 | windowLevel 不够或被系统 window 遮住 |
| 面板出现但为空 | 数据库路径/表结构问题，把 `Shortcuts.sqlite` 的表名发我 |

## 构建

推送到 `main` 会自动跑 GitHub Actions（`.github/workflows/build.yml`）。CI 不依赖 Theos：直接用 `clang` 编译两个架构、`ld64.lld` 链接、`ldid` 签名、`scripts/make_fat.py` 合 fat、`dpkg-deb` 打包。产物进 Actions artifact，同时覆盖上传到 Release `v1.0.0`。

在设备上（Apelin）构建：`apelin/build.sh` 是 external 构建脚本，`apelin-project.json` 指向它。`apelin_project_build` 会用设备上的 toolchain 编 `arm64e`（roothide）或 `arm64 + arm64e`（rootless）、`ldid -S` 签名、装到 `Library/ControlCenter/Bundles/ShortcutDockCC.bundle`，只往 `$APELIN_PACKAGE_DIR` 写一个 `.deb`。细节见 `AGENTS.md`。

本地同样流程：

```sh
sudo apt install clang lld
curl -L -o /tmp/sdk.tar.xz https://github.com/theos/sdks/releases/latest/download/iPhoneOS16.5.sdk.tar.xz
mkdir -p ~/sdk && tar -xJf /tmp/sdk.tar.xz -C ~/sdk
# 按 workflow 里的命令编译、合 fat、dpkg-deb 打包
```

## 仓库

https://github.com/mingzi88066/ShortcutDockCC

## 两个可并存的插件

仓库里有**两套完整源码**，编译后是两个互不冲突的包：

| 包 | 源码 | bundle | daemon | 偏好域 |
| --- | --- | --- | --- | --- |
| `com.shortcutdock.cc` 1.3.26 | `ShortcutDockCC.m`、`ShortcutDockCC/Resources`、`Daemon/` | `ShortcutDockCC.bundle` | `shortcutdockd` | `com.shortcutdock.cc` |
| `com.shortcutdock.plus` 1.4.4 | `ShortcutDockPlus/ShortcutDockPlus.m`、`ShortcutDockPlus/`、`DaemonPlus/` | `ShortcutDockPlus.bundle` | `shortcutdockplusd` | `com.shortcutdock.plus` |

两套源码的差別只在标识与类名（`SDP` 前缀），功能相同；两个包可以同时安装，各用各的 daemon 与偏好域。

构建开关（`apelin/build.sh`）：

- 无标记文件 → 构建 `com.shortcutdock.cc`
- `touch Probe/.target-plus` → 构建 `com.shortcutdock.plus`
- `touch Probe/.no-provider` → 不打包 CCSupport 模块提供者（当前默认，单磁贴）
