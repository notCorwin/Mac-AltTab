# Mac AltTab

让 macOS `⌘ + Tab` 模仿 Windows `Alt + Tab`，按 **单个窗口（而不是按应用）** 切屏。

<img width="1710" height="1112" alt="screenshot" src="https://github.com/user-attachments/assets/9bc17199-b407-4fd1-8c03-c46057cba577" />

## 安装

一键下载并安装最新 Release 到 `/Applications`：

```bash
curl -fsSL https://raw.githubusercontent.com/notCorwin/Mac-AltTab/main/scripts/install.sh | bash
```

或在本地仓库中从源码编译并安装：

```bash
./scripts/install.sh
```

更多选项（指定版本、安装目录、仅从源码构建或卸载）可查看 `./scripts/install.sh --help`。

## 需要的系统权限

首次运行会自动弹出设置面板引导授权：

1. **辅助功能**：拦截 `Cmd + Tab`。
2. **录屏与系统录音（可选）**：用于窗口缩略图。
