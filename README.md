# Mac AltTab

让 macOS `⌘ + Tab` 模仿 Windows `Alt + Tab`，按 **单个窗口（而不是按应用）** 切屏。

<img width="1710" height="1112" alt="screenshot" src="https://github.com/user-attachments/assets/9bc17199-b407-4fd1-8c03-c46057cba577" />

## 安装

```bash
curl -fsSL https://raw.githubusercontent.com/notCorwin/Mac-AltTab/main/install.sh | bash
```

从源码构建安装：

```bash
curl -fsSL https://raw.githubusercontent.com/notCorwin/Mac-AltTab/main/install.sh | bash -s -- --source
```

## 需要的系统权限

首次运行会自动弹出设置面板引导授权：

1. **辅助功能（必需）**：拦截 `Cmd + Tab`。
2. **录屏与系统录音（推荐）**：用于窗口缩略图。
