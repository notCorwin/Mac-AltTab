<img src="assets/icon.svg" width="64" height="64" alt="">

# Mac AltTab

一个原生 Swift / SwiftUI 开发的 macOS 菜单栏工具，让本机的 `⌘ Cmd + Tab` 模仿 Windows `Alt + Tab` 的交互方式——**按单个窗口（而不是按应用）以最近使用顺序（MRU）遍历切换**，并支持跨桌面空间（Spaces）、全屏窗口、同应用多窗口独立置顶与实时窗口缩略图。

## 核心特性

- **逐窗口遍历（Window-level MRU）**：同一应用开多个窗口（例如多个 Chrome / VS Code 窗口）时，分别作为独立卡片按最近使用顺序排列，切换时仅将目标窗口置顶，不会把该应用的其它无关窗口一起拉到最前面。
- **即时弹出切换面板**：按下 `⌘ + Tab` 立即显示毛玻璃网格面板，轻按松开在最近两个窗口之间来回切换，按住 `⌘` 键可用 `Tab` 或方向键继续遍历。
- **跨空间 & 最小化支持**：支持列出并切换到其它桌面空间（Spaces）、全屏空间以及已最小化 / 已隐藏的窗口。
- **实时窗口缩略图**：基于 macOS 14+ `ScreenCaptureKit` 异步捕获并缓存窗口实时预览；未授予录屏权限时自动优雅降级为应用图标与标题卡片。
- **可自定义快捷键**：支持 `⌘ Command + Tab`（默认）或 `⌥ Option + Tab`。

## 快捷键说明

| 快捷键 | 功能 |
| --- | --- |
| `⌘ + Tab` | 打开面板并选中上一个窗口 / 向前遍历 |
| `⌘ + ⇧ + Tab` | 反向遍历窗口 |
| `←` `→` `↑` `↓` | 在窗口网格中上下左右移动选中项 |
| 松开 `⌘` 或按 `Enter` / `Space` | 切换到当前选中窗口 |
| `Esc` 或 `⌘ + .` | 取消切换并关闭面板 |
| `⌘ + W` | 关闭当前选中的窗口 |
| `⌘ + M` | 最小化当前选中的窗口 |
| `⌘ + H` | 隐藏选中窗口所属应用 |
| `⌘ + Q` | 退出选中窗口所属应用 |

## 构建与运行

需要 macOS 14.0+ 及 Swift 6 工具链（Xcode 或 Command Line Tools）。

### 1. 打包为原生 `.app` 应用

```bash
chmod +x scripts/build_app.sh
./scripts/build_app.sh
```

打包完成后会生成 `build/MacAltTab.app`，可直接启动或复制到 `/Applications`：

```bash
open build/MacAltTab.app
# 或安装到应用程序目录：
cp -R build/MacAltTab.app /Applications/
```

### 2. 授予系统权限

首次运行会自动弹出设置面板引导授权：

1. **辅助功能权限（必需）**：`系统设置 → 隐私与安全性 → 辅助功能`，勾选 **MacAltTab**。授予后应用会自动检测并立即开始拦截 `Cmd + Tab`。
2. **录屏权限（可选）**：`系统设置 → 隐私与安全性 → 录屏与系统录音`，勾选 **MacAltTab** 后即可显示实时窗口缩略图预览。

> 提示：如果后续重新构建覆盖了 `MacAltTab.app`，由于 ad-hoc 签名变更，可能需要在「辅助功能」列表中先取消再重新勾选一次 `MacAltTab`。

### 3. 运行单元测试

```bash
swift test
```
