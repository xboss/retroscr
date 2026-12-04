# retroscr

一个 macOS 桌面 CRT 后处理工具。使用 Rust + Metal 实现 GPU 渲染，少量原生 Objective-C 系统桥接负责 ScreenCaptureKit、AppKit 和 CoreVideo。无需注入目标进程，不修改目标应用代码。

这是独立实现的最小版本，设计思路参考 ShaderGlass；不包含 ShaderGlass 源码和 RetroArch Shader 资源。

## 功能

- 主显示器实时捕获（请求最高 60 FPS，实际帧率取决于系统更新频率和 GPU 性能）。
- 置顶、无边框、鼠标穿透的桌面覆盖层，原始应用继续接收键盘和鼠标事件。
- 按进程 ID 排除自己的窗口；找不到进程时按窗口 ID 排除；无法排除时拒绝启动捕获。
- 菜单栏开关、五种特效预设、自定义设置窗口（实时调整六项参数、自动保存），停用时停止捕获；显示器变化、睡眠或退出登录会停用，重新启用即可。
- Retina 输出、无 CPU 像素读回、无音频采集、不保存或上传屏幕数据。
- 不采集系统光标，真实光标保持清晰；不需要辅助功能权限。

## 构建与启动

要求：macOS 13 或以上、Metal 支持、Rust stable、Xcode Command Line Tools。

```sh
# 已安装 Rust / Xcode CLT 则略过对应步骤
xcode-select --install
# https://rustup.rs/ 安装 Rust

# 解压源码后，在 retroscr 目录执行
cargo test
./scripts/package-macos.sh
open dist/retroscr.app
```

首次运行允许系统的屏幕录制权限：系统设置 → 隐私与安全性 → 屏幕与系统音频录制（较旧系统为“屏幕录制”）。授权后退出并重新打开 retroscr.app。建议从固定路径运行同一个 app，避免反复构建或移动导致系统重新询问授权。

调试时也可以执行 `cargo run --release`，但从 Terminal 启动的屏幕录制授权归属可能不同；推荐优先运行 `.app`。如需看日志：

```sh
./dist/retroscr.app/Contents/MacOS/retroscr
```

不要同时启动多个实例，否则一个实例可能捕获另一个实例。通过菜单栏 Quit retroscr 正常退出；如果菜单栏因为刘海或空间不足没有显示，可用活动监视器结束 retroscr，或 `killall retroscr`。

## 菜单栏使用

启动后右上角显示 RS / RS On。默认自动启用 Soft CRT；之后自动恢复上次选择的预设或 Custom。

| 菜单 | 作用 |
| --- | --- |
| Disable overlay / Enable overlay | 停止或启动屏幕捕获及覆盖层 |
| Soft CRT | 轻度扫描线和 RGB 荫罩（默认，适合文字） |
| Classic CRT | 更明显的扫描线、荫罩和暗角 |
| Scanlines only | 只有扫描线，无几何扭曲和 RGB 荫罩 |
| Curved CRT | 模拟 CRT 曲面；边缘图像与原始点击位置可能不一致 |
| Passthrough | 无特效，便于检查画面位置和方向 |
| Custom | 恢复上次保存的自定义参数 |
| Settings... | 打开 CRT 参数设置窗口（菜单快捷键 Command+,） |
| Screen Recording Settings... | 打开系统权限设置 |
| Quit retroscr | 退出应用 |

曲面模式仅改变视觉效果，不重映射鼠标坐标。日常桌面操作推荐使用 Soft CRT。浮动窗口保持在普通应用上方但低于系统菜单栏、Dock 与部分系统窗口；它不是系统显示驱动，因此不能保证覆盖所有独占全屏、受保护视频或系统安全界面。

## 自定义设置（v0.2.0）

点击菜单栏 RS → Settings... 打开原生设置窗口。设置窗口始终位于覆盖层上方，拖动滑块会立即刷新覆盖层（即使桌面静止）。无需重启应用或重新创建 Metal Pipeline。覆盖层停用时也可以修改参数，下次启用时应用。

| 参数 | 取值范围（UI） | 含义 |
| --- | --- | --- |
| Scanlines | 0–100%，步长 0.5% | 扫描线暗化强度 |
| RGB mask | 0–100%，步长 0.5% | RGB 荫罩强度 |
| Curvature | 0–25%，步长 0.5% | 曲面模拟，0% 保持鼠标点击位置与画面一致 |
| Vignette | 0–100%，步长 0.5% | 暗角强度 |
| Scanline period | 2–12 px，步长 0.5 px | 扫描线周期（物理像素，不是逻辑 point） |
| Brightness | 50–200%，步长 1% | 亮度乘数，100% 无补偿 |

选择预设会应用其默认参数；拖动任意滑块后自动进入 Custom，并保存整组参数。切换内置预设不会覆盖最后一次 Custom，重新选择 Custom 可恢复。Restore Defaults 恢复 Soft CRT 并重置保存的 Custom，Done 关闭窗口（设置已经保存）。

设置通过 NSUserDefaults 保存，正常运行 `.app` 时使用 `local.retroscr.app` 偏好域（`CRTSettings.v1` 键）；无需额外配置文件或依赖。CLI 启动与 `.app` 的偏好域可能不同。内置预设的扫描线周期会根据主显示器 Retina 缩放选择 3 或 4 px，自定义周期固定为用户所设物理像素数。

正常的按进程排除捕获模式会排除整个 retroscr 应用（含设置窗口）。罕见的按窗口 ID 回退模式会强制排除覆盖层，并排除枚举到的设置窗口；如果设置窗口在枚举时不可见而未被列出，后续打开时可能进入捕获画面，但覆盖层自身仍不会被递归捕获。设置窗口位于覆盖层上方。

## 目录结构

```text
retroscr/
├── Cargo.toml
├── build.rs                 # 编译并链接原生系统桥接
├── src/
│   ├── main.rs              # Rust 入口，启动 AppKit 主循环
│   ├── preset.rs            # CRT 参数及单元测试
│   └── renderer.rs          # Rust Metal 渲染器和 FFI
├── shaders/
│   └── crt.metal            # 全屏三角形 + CRT 片元着色器
├── native/
│   ├── bridge.h             # Rust / Objective-C ABI
│   └── bridge.m             # 捕获、纹理互操作、窗口、菜单及生命周期
├── packaging/
│   └── Info.plist
├── scripts/
│   └── package-macos.sh     # 构建、打包与 ad-hoc 签名
└── .github/workflows/
    └── macos.yml            # GitHub Actions macOS 构建
```

## 工作原理

```text
SCShareableContent + SCContentFilter (exclude self)
    -> SCStream (BGRA8, requested 60 FPS)
    -> CMSampleBuffer / CVPixelBuffer (IOSurface)
    -> CVMetalTextureCacheCreateTextureFromImage
    -> MTLTexture (no CPU readback/upload)
    -> Rust Metal Renderer
         -> single fullscreen triangle
         -> crt_fragment (scanlines / RGB mask / optional curvature)
    -> CAMetalLayer drawable
    -> NSWindow (floating, ignoresMouseEvents)
```

系统桥接负责 AppKit 主线程和 ScreenCaptureKit 回调。捕获及 Metal 渲染在同一串行队列；主线程更新菜单、窗口和设置，通过原子结构体属性发布整组 CRT 参数快照，避免渲染线程读到混合状态。连续滑块变化会合并重绘请求。GPU pipeline 初始化一次，逐帧使用捕获纹理直接渲染到 drawable。为了让首版的资源生命周期简单可靠，渲染提交后等待 GPU 命令完成，再释放 CVMetalTexture；这一做法不涉及 CPU 像素读回，但会限制 CPU/GPU 重叠。保留一张最新 CVPixelBuffer 供静止画面时切换预设，旧 buffer 在下一帧释放。暂停或关闭时先隐藏窗口并阻止旧回调，再停止 SCStream。

如果 GPU 或 WindowServer 负载较高，可把 `native/bridge.m` 中 `CMTimeMake(1, 60)` 改成 `CMTimeMake(1, 30)` 以降低捕获更新频率。特效强度可通过设置窗口调整；内置预设和参数校验在 `src/preset.rs`，算法在 `shaders/crt.metal`。

## 参考

- [Apple: Capturing screen content in macOS](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos)
- [Apple: SCContentFilter](https://developer.apple.com/documentation/screencapturekit/sccontentfilter)
- [Apple: CVMetalTextureCacheCreateTextureFromImage](https://developer.apple.com/documentation/corevideo/cvmetaltexturecachecreatetexturefromimage)
- [metal-rs 0.33.0](https://docs.rs/metal/0.33.0/metal/)
