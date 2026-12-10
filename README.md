# Mac AltTab

让 macOS `⌘ + Tab` 模仿 Windows `Alt + Tab`，按 **单个窗口（而不是按应用）** 切屏。

<img width="1710" height="1112" alt="screenshot" src="https://github.com/user-attachments/assets/9bc17199-b407-4fd1-8c03-c46057cba577" />

## 安装

一键从源码编译并安装到 `/Applications`（需要 Xcode Command Line Tools，如未安装可先运行 `xcode-select --install`）：

```bash
curl -fsSL https://raw.githubusercontent.com/notCorwin/Mac-AltTab/main/install.sh | bash
```

或在本地仓库中直接运行：

```bash
./install.sh
```

更多选项（指定版本、安装目录、不自动启动或卸载）可查看 `./install.sh --help`。

## 需要的系统权限

首次运行会自动弹出设置面板引导授权：

1. **辅助功能**：拦截 `Cmd + Tab`。
2. **录屏与系统录音（可选）**：用于窗口缩略图。
