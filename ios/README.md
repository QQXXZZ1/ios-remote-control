# iOS 端编译安装步骤（rootless，iOS 16 / Dopamine）

## 前置：编译环境（纯 Windows 必须走 WSL2）

本机沙箱无法调用 `wsl.exe`，以下步骤需你在系统侧手动完成：

```powershell
# 1. 管理员 PowerShell 安装 WSL2 + Ubuntu
wsl --install -d Ubuntu-22.04

# 2. 进入 Ubuntu 后安装依赖
sudo apt update
sudo apt install -y clang ldid perl git make curl unzip

# 3. 安装 Theos
git clone --recursive https://github.com/theos/theos.git ~/theos

# 4. 安装 rootless 打包工具（Dopamine 用 rootless）
#    Theos 自带 rootless 支持，无需额外工具；依赖由 dpkg-deb 打包
```

## 编译

```bash
cd ios-remote-control/ios
make clean
make package        # 或 make package THEOS_PACKAGE_SCHEME=rootless
```

产物为 `packages/*.deb`。

## 安装到手机

1. 把 `.deb` 传到手机（隔空投送 / 网盘 / `scp`）。
2. 打开 **Sileo**（Dopamine 自带包管理器）→ 文件 → 导入 `.deb` → 安装。
3. 重启 SpringBoard（或软重启），插件即可生效。

> 无需 Apple 开发者账号。rootless tweak 由 ElleKit 注入，不涉及签名。

## 验证

安装后在手机确认两个端口已监听（可在 SSH 里执行）：

```bash
# Dopamine 自带 OpenSSH，SSH 到手机后：
netstat -an | grep -E '61000|61001'
```

然后在 PC 端运行 `python client.py <手机IP>` 应能看到画面。

## 排错要点

- 若画面黑屏：确认 `getScreenRenderingImage()` 在目标 iOS 16 小版本可用；必要时改用 `_UICreateScreenUIImage()` 或 `SBSScreenSnapshotter` 作为备选采集方案。
- 若编码失败：检查 `kCVPixelFormatType_32BGRA` 与 VideoToolbox 的像素格式匹配（不同机型可能需 32ARGB）。
- 若帧率低：软件色彩转换是瓶颈，优化方向为直接取 SpringBoard layer 的 IOSurface 做零拷贝采集。
