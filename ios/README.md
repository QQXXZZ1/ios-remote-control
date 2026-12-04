# iOS 端编译与安装（rootless，iOS 16 / Dopamine）

编译在 **GitHub Actions 云端**完成，无需本地 WSL2 / macOS / Xcode。推送到 GitHub 仓库即自动触发。

## 云端编译流程

`.github/workflows/build.yml` 在 GitHub Actions 的 Ubuntu 构建机上自动完成：

1. 安装系统依赖（clang、libplist-dev、libssl-dev、fakeroot 等）
2. 安装 Theos（`git clone --recursive`，含 logos/nic 子模块）
3. 安装 iOS 16.5 SDK（sparse-checkout 只拉 `iPhoneOS16.5.sdk`，快）
4. 编译 ldid 签名工具
5. `make package` 产出 `.deb`

## 触发与下载

1. 把代码 push 到 GitHub 仓库（`main` 分支，改动 `ios/**` 即触发）。
2. 打开仓库 → **Actions** → 本次运行 → 构建成功后，在底部 **Artifacts** 下载 `iOSRemote-deb`（含 `*.deb`）。

> 首次编译需下载 Theos + SDK，约 3–5 分钟。失败时另有 `build-log` 产物可查看完整编译日志。

## 安装到手机

1. 把 `.deb` 传到手机（隔空投送 / 网盘 / `scp`）。
2. 打开 **Sileo**（Dopamine 自带包管理器）→ 文件 → 导入 `.deb` → 安装。
3. 重启 SpringBoard（或软重启），插件即生效。

> 无需 Apple 开发者账号。rootless tweak 由 ElleKit 注入。

## 验证

安装后在手机确认两个端口已监听（Dopamine 自带 OpenSSH，SSH 到手机后）：

```bash
netstat -an | grep -E '61000|61001'
```

然后在 PC 端运行 `python client.py <手机IP>` 应能看到画面。

## 排错要点

- 画面黑屏：确认 `getScreenRenderingImage()` 在目标 iOS 16 小版本可用；必要时改用 `_UICreateScreenUIImage()` 或 `SBSScreenSnapshotter` 作为备选采集方案。
- 编码失败：检查 `kCVPixelFormatType_32BGRA` 与 VideoToolbox 像素格式匹配（不同机型可能需 32ARGB）。
- 帧率低：软件色彩转换是瓶颈，优化方向为直接取 SpringBoard layer 的 IOSurface 做零拷贝采集。
- 本地也想编译时（可选）：`cd ios && make package`，需先装好 Theos + SDK + ldid（照 `.github/workflows/build.yml` 的步骤手动做即可）。
