# iOS 端编译与安装（rootless，iOS 16 / Dopamine）

编译在 **Gitee Go 云端**完成，无需本地 WSL2 / macOS / Xcode。推送到 Gitee 仓库即自动触发。

## 云端编译流程

`.workflow/build.yml` 在 Gitee Go 的 Linux 构建机上自动完成：

1. 安装系统依赖（clang、lld、fakeroot、dpkg-dev、libssl-dev、libplist-dev 等）
2. 安装 Theos（`git clone --recursive`，含 logos/nic 子模块）
3. 安装 iOS 16.4 SDK（从 Gitee 镜像 `xlsn0w/ios-private-theos-sdks` 拉取，国内高速）
4. 编译 ldid 签名工具
5. `make package` 产出 `.deb`

## 触发与下载

1. 把代码 push 到 Gitee 仓库（`main` 分支）→ 自动触发流水线。
2. 打开仓库 → **流水线**（CI/CD）→ 找到本次运行 → 构建成功后，在**制品/产物**里下载 `BUILD_ARTIFACT`（含 `*.deb`）。

> 首次编译需下载 Theos + SDK，约 3–6 分钟。若因访问 GitHub 抖动失败，直接**重跑**流水线即可。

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
- 本地也想编译时（可选）：`cd ios && make package`，需先装好 Theos + SDK + ldid（见 `.workflow/build.yml` 的步骤，可手动照做）。
