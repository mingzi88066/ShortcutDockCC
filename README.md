# Shortcut Dock CC

控制中心里的「快捷指令面板」——点一下磁贴，弹出一张面板，网格列出你所有的快捷指令，点哪个就跑哪个。

- 形态：**越狱插件**（CCSupport 的 Control Center bundle），rootless
- 依赖：`com.opa334.ccsupport`，iOS 15 及以上
- 产物：`.deb`（Sileo / Zebra 安装），不是 App Store 的 ipa

## 这个版本做了什么

最初的做法是用 `presentViewController:` 弹面板。控制中心本身就是一张 cover sheet，从非第一方 bundle 往它上面 present，在 iOS 16/17 上经常**静默失败**：不报错、不崩溃，就是没反应。

现在不 present：

1. **面板放进自建 `UIWindow`**，`windowLevel = 100000`。它不受控制中心的 present 链、也不受控制中心收起的影响，物理上盖在所有东西上面。
2. **磁贴有两条点击路径**：`CCUIToggleModule -setSelected:` 回调，以及磁贴内容里一个真实的 `UIButton`。任一条通就能开面板，CCSupport 内部实现变了也不会再变哑巴。
3. 磁贴外观改成一个半透明底板 + 白色闪电 + 「快捷指令」小字，**能一眼确认新版装上了**（旧版只有一个光秃秃的图标）。

## 安装

1. 越狱环境（Dopamine / RootHide 等 rootless）并已装 CCSupport
2. Sileo / Zebra 安装 `shortcutdock-cc` 的 deb（装完会自动 respring）
3. 设置 → 控制中心 → **移除旧的「快捷指令面板」再重新添加**
4. 点磁贴

## 设置页

设置 → 控制中心 → 「快捷指令面板」右侧 `>`：

- 当前读到多少个快捷指令
- **预览面板效果**：不用去控制中心就能验证列表和界面
- 重新读取 / 打开「快捷指令」App

## 原理

- **列表**：只读打开 `/var/mobile/Library/Shortcuts/Shortcuts.sqlite`，先找 `*SHORTCUT*` 表、再退到 `*WORKFLOW*` 表，只认有 `ZNAME` 列的表；有 `ZTOMBSTONE` 列时过滤已删除项。路径不存在时再扫 AppGroup 容器。
- **运行**：`shortcuts://run-shortcut?name=<名字>`，优先 `CCUIContentModuleContext -openURL:completionHandler:`（顺带收起控制中心），失败退到 `UIApplication`，再退到 `LSApplicationWorkspace`。
- **面板**：自建 `UIWindow`（level 100000）承载面板，关闭时把 window 隐藏并释放。
- **设置页**：`PSListController` 只在 Preferences 进程存在，所以用 `objc_allocateClassPair` 运行时建类。链接 Preferences 会让 bundle 在 SpringBoard 里整体加载失败。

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

本地同样流程：

```sh
sudo apt install clang lld
curl -L -o /tmp/sdk.tar.xz https://github.com/theos/sdks/releases/latest/download/iPhoneOS16.5.sdk.tar.xz
mkdir -p ~/sdk && tar -xJf /tmp/sdk.tar.xz -C ~/sdk
# 按 workflow 里的命令编译、合 fat、dpkg-deb 打包
```

## 仓库

https://github.com/mingzi88066/ShortcutDockCC
