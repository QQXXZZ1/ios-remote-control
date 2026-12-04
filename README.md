# iOS Remote Control（局域网 iOS 远程控制）

复刻 RemotePro 核心能力的自研版本：PC 通过局域网实时显示并控制一台**越狱 iOS 设备**。

> 自用场景（自己越狱的设备）合法。请勿用于商业分发，商业分发会触碰苹果 App Store 条款。

## 可行性结论

| 环节 | 方案 | 依赖 |
|------|------|------|
| 屏幕采集 | 注入 SpringBoard，调用私有函数 `getScreenRenderingImage()` | 越狱（root 权限） |
| 视频编码 | VideoToolbox 硬件 H.264 | iOS 系统框架 |
| 视频传输 | 裸 TCP 推 Annex-B H.264 字节流 | 局域网 |
| 画面显示 | PC 端 FFmpeg（PyAV）解码 + PySide6 渲染 | Python |
| 触摸回控（阶段二） | IOHIDEvent 合成触摸事件 | 越狱（参考 simulatetouch） |

## 目标环境

- iPhone：iOS 16，Dopamine（rootless）越狱
- PC：Windows，Python 3.13（已确认本机存在）
- 编译：**GitHub Actions 云端编译**（无需本地 WSL/macOS），配置见 `.github/workflows/build.yml`

## 技术栈

| 端 | 技术 |
|----|------|
| iOS | Theos（rootless）+ Objective-C + ElleKit 注入 + VideoToolbox |
| PC | Python 3.13 + PySide6（GUI）+ PyAV/FFmpeg（解码）|

## 通信协议（v1）

两条独立 TCP 连接，均由 iOS 端作为 server 监听：

### 1. 视频通道（端口 61001）
- iOS 接受连接后，持续写入 **Annex-B 格式 H.264 字节流**（每帧 NAL 前带 `00 00 00 01` 起始码）。
- 关键帧前先写 SPS、PPS；之后按 IDR → P 帧顺序推送。
- PC 端用 `av.open("tcp://<ip>:61001", format="h264")` 直接解码，无需自定义封包。

### 2. 控制通道（端口 61000，阶段二启用）
- 按行分隔的 JSON 文本（`\n` 结尾），方向 PC → iOS：

```json
{"t":"tap","x":320,"y":480}
{"t":"d","x":320,"y":480}
{"t":"m","x":322,"y":481}
{"t":"u","x":322,"y":481}
{"t":"key","code":42}
```

字段说明：`tap`=单击，`d/m/u`=按下/移动/抬起（多点触控用 `id` 区分，阶段二实现），`key`=键盘。

## 目录结构

```
ios-remote-control/
├── README.md            # 本文件
├── ios/                 # iOS 端 tweak（Theos rootless）
│   ├── Makefile
│   ├── control
│   ├── Tweak.xm
│   └── README.md        # 编译安装步骤
└── pc/                  # PC 端原型
    ├── client.py
    └── requirements.txt
```

## 阶段计划

1. **阶段一（MVP，单向投屏）**：PC 实时看到 iPhone 画面 —— 验收标准：延迟 < 200ms、流畅。
2. **阶段二（回控）**：PC 鼠标/键盘 → 触摸注入。
3. **阶段三（打磨）**：帧率/码率自适应、画面旋转、多分辨率、断线重连。
4. **阶段四（可选）**：打包成独立 exe（PyInstaller），或迁移 C#/WPF。

## 快速开始

### PC 端（本机可直接跑）

```bash
cd pc
pip install -r requirements.txt
python client.py <iPhone的局域网IP>
```

### iOS 端（GitHub Actions 云端编译，见 `ios/README.md`）

编译产出 `.deb`，传到手机后用 Sileo 安装即可（无需 Apple 开发者账号）。

## 已知风险

- `getScreenRenderingImage()` 需在 SpringBoard 进程上下文调用，注入点需真机验证。
- 纯软件色彩转换（CGImage→CVPixelBuffer）有性能开销，首版可能 15–30fps；优化路径是直接取 layer 的 IOSurface。
- 不同 iOS 16 小版本（16.0–16.5.1）私有 API 表现可能有差异，需按实际版本微调。
- 编译在 GitHub Actions 云端完成，theos/sdks/ldid 均为同域拉取，网络稳定；首次约 3–5 分钟。
