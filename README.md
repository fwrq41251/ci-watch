# CI Watch

macOS 菜单栏 GitLab CI 监听工具。支持监听多个 MR 或流水线、估算测试进度、同步自己创建的开放 MR，以及在流水线成功或失败时发送系统通知。

## 安装

将构建得到的 `CI Watch.app` 拖入“应用程序”并打开。首次打开时，在菜单栏面板填写 GitLab 主机名和具有 `read_api` 权限的个人访问令牌。令牌只保存在本机 macOS 钥匙串中。

当前项目尚未发布安装包或提供开发者签名及公证；自行构建的应用首次打开时可能需要在系统设置中允许。

## 从源码构建

需要 macOS 13 或更高版本，以及 Xcode Command Line Tools：

```sh
sh build.sh
open "dist/CI Watch.app"
```

构建后的应用不依赖 Python 或 GitLab CLI。点击菜单栏图标查看任务、添加 MR 或流水线链接；齿轮按钮用于更改 GitLab 主机或令牌，右键菜单栏图标退出。

应用定期同步当前账号创建的开放 MR。测试进度根据作业日志和历史测试报告估算，未结束时百分比可能变化。任务保存在 `~/Library/Application Support/CI Watch/Tasks`。
