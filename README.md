# CI Watch

macOS 菜单栏中的 GitLab CI 监听工具。支持监听多个 MR 或流水线、显示测试进度、同步当前用户创建的开放 MR，以及在流水线成功或失败时发送系统通知。

测试数量根据 CI 作业日志和测试报告估算，尚未结束时百分比可能变化。

## 环境

- macOS 13 或更高版本，以及 Xcode Command Line Tools。
- Python 3 和 GitLab CLI `glab`；需先登录你的 GitLab 服务器。
- 在系统设置中允许 CI Watch 发送通知。

## 安装

在仓库目录执行：

```sh
mkdir -p "$HOME/.local/bin" "$HOME/.local/share/ci-watch/CI Watch.app/Contents/MacOS"
cp ci-watch "$HOME/.local/bin/ci-watch"
chmod +x "$HOME/.local/bin/ci-watch"
cp Info.plist "$HOME/.local/share/ci-watch/CI Watch.app/Contents/Info.plist"
swiftc -O -target "$(uname -m)-apple-macosx13.0" CIWatch.swift \
  -o "$HOME/.local/share/ci-watch/CI Watch.app/Contents/MacOS/CIWatch"
codesign --force --sign - "$HOME/.local/share/ci-watch/CI Watch.app"
```

将以下命令中的 `gitlab.example.com` 替换为你的 GitLab 主机名，然后登录：

```sh
glab auth login --hostname gitlab.example.com
```

运行 `~/.local/bin/ci-watch --menu` 启动，点击菜单栏图标，首次使用时在面板中填写 GitLab 主机名并保存。齿轮按钮可以更改主机名。右键菜单栏图标退出。可以在面板里粘贴 GitLab MR 或流水线链接；应用也会定期同步当前账号创建的开放 MR。

任务保存在 `~/Library/Application Support/CI Watch/Tasks`，不会提交到仓库。GitLab 登录信息由 `glab` 管理。
