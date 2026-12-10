# Mac AltTab

让 macOS `⌘ + Tab` 模仿 Windows `Alt + Tab`，按 **单个窗口（而不是按应用）** 切屏。

<img width="1710" height="1112" alt="screenshot" src="https://github.com/user-attachments/assets/9bc17199-b407-4fd1-8c03-c46057cba577" />

## 安装

一键安装到 `/Applications`（自动下载预编译包并校验 SHA-256，无需安装 Xcode 或其他开发工具）：

```bash
curl -fsSL https://raw.githubusercontent.com/notCorwin/Mac-AltTab/main/install.sh | bash
```

卸载：

```bash
curl -fsSL https://raw.githubusercontent.com/notCorwin/Mac-AltTab/main/install.sh | bash -s -- --uninstall
```

更多选项（指定版本、安装目录、`--from-source` 本地编译等）可运行 `curl -fsSL https://raw.githubusercontent.com/notCorwin/Mac-AltTab/main/install.sh | bash -s -- --help`。

## 需要的系统权限

首次运行会自动弹出设置面板引导授权：

1. **辅助功能**：拦截 `Cmd + Tab`。
2. **录屏与系统录音（可选）**：用于窗口缩略图。
