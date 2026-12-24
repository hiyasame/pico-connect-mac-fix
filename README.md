# PICO Connect Mac Fix

针对 **Apple Silicon（M 系列芯片）macOS** 上 **PICO Connect** 双屏/4K 桌面串流严重丢帧、高延迟问题的**开源非侵入式优化补丁**。

- **零修改官方原版**：不改动 `/Applications/PICO Connect.app` 和 `/Library/Application Support/PICO Streaming Service.app` 中的任何文件。
- **一键隔离安装**：仅克隆约 **27 MB** 的串流服务副本到 `~/Applications/PICO-Connect-Fix/`，从源码本地编译 `libpicofix.dylib` 并通过 `DYLD_INSERT_LIBRARIES` 注入。
- **随时一键恢复**：一条命令切回官方原版服务或彻底卸载。

> **兼容性与免责声明**：
> - **本工具目前仅针对 `PICO Connect 20.7.5` / `PICO Streaming Service (ps_server) 2.5.7.5` 适配并实测通过，暂不保证兼容其他版本**（升级或降级后底层符号、编码参数或 IPC 行为可能变化）。
> - 本项目为非官方社区性能优化工具，**不包含、不分发任何 PICO 官方二进制或资源文件**，仅在用户本地对自己合法安装的 PICO Connect 服务副本加载开源动态库。
> - 实测环境：**Apple M2 Max / macOS 26.5.1 / PICO Connect 20.7.5 (`ps_server 2.5.7.5`)**。

[English README](./README.en.md)

---

## 一、原版为什么会严重丢帧？

在 **M2 Max（30 核 GPU / 32 GB）+ 千兆局域网（Wi-Fi 5GHz 80MHz，RTT ~4.9 ms / 0 丢包）** 实测原版桌面串流（主屏 `4096×2304 @ 90fps` + 内置屏 `3072×1984 @ 90fps`，HEVC 8-bit）时，丢帧率高达 **33% ~ 64.5%**，单帧耗时 `32 ~ 65 ms`（90fps 预算仅 `11.11 ms`）。

排查定位出 7 个叠加根因：

1. **Apple `AVE` 在 `RealTime=true` 下固定 3 秒降档（最隐蔽的元凶！）**：无干扰纯 `VideoToolbox` 逐秒基准证实，只要开启 `kVTCompressionPropertyKey_RealTime=true`，几乎所有参数组合都会在 **`t = 3.0s` 准时掉进慢档**（`4096×2304`: `12.3 → 15.8 ms`；标准 4K `3840×2176`: `11.7 → 21.0 ms`；`3840×2160` 甚至飙升至 `56.1 ms`）。**将其设为 `false` 后，掉档彻底消失，18 秒稳如直线。**
2. **隐藏属性 `MotionEstimationSearchMode` 默认选了最慢档位**：M2 Max `ave.hevc` 默认使用 `mode=4`（搜索范围 `320×192`，`CacheMode=1`）。改为 **`mode=0`（`192×96`，`CacheMode=0`）** 后，`4096×2304` 白捡 **`-2.55 ms/帧`**（`12.16 → 9.61 ms`），`3840×2176` 白捡 **`-3.6 ms/帧`**，且搜索面积仍是 `mode=6`（`96×64`）的 **4 倍**。
3. **VideoToolbox 缺少关键低延迟/速度开关**：原版未设置 `PrioritizeEncodingSpeedOverQuality=true`、`MaximizePowerEfficiency=false` 和 `SpatialAdaptiveQPLevel=Disable`，且允许高达 `140~168 Mbps` 的平均码率与 `440~670 Mbps` 瞬时突发尖峰。
4. **输入格式为 `BGRA`（37.7 MB/帧）**：原版 `ScreenCaptureKit` 抓取 `BGRA` 后送入 `VideoToolbox`，实测 `4K@90fps` 下仅输入格式差异就比原生 `420v (NV12)` 慢约 **4.0 ms/帧**（`15.89 ms` vs `11.91 ms`）。
5. **Apple `VTEncoderXPCService` 双会话降档锁死**：同进程内只要先后有两个实时 HEVC `VTCompressionSession` 都开始编码，后编码的会话（甚至两块屏一起）会被系统持久打进慢档——实测 **`3072×1984` 单独跑仅 `7.43 ms`，与 `4K` 双会话共存时暴跌到 `25.9 ~ 27.5 ms`（慢 3.3 倍）**！
6. **误开的 `EnableLowLatencyRateControl` 会腰斩吞吐**：本地基准验证过，在 Apple Silicon 4K HEVC 上开启该选项（对应 FFmpeg `AV_CODEC_FLAG_LOW_DELAY`）会让吞吐暴跌至 `41.5 fps (24.09 ms)`。本项目**严禁**开启它。
7. **高频 `debug` 日志持续刷盘**：原版 `ps_server` 默认输出全量 debug 日志，每 5 分钟写入 20 MB。

---

## 二、具体做了哪些改动？（[src/picofix.m](./src/picofix.m)）

本补丁通过 macOS 原生 `DYLD_INTERPOSE` 拦截 VideoToolbox / Metal 接口，**不修改 `ps_server` 磁盘二进制指令**：

| # | 改动项 | 具体实现 |
| :-: | :--- | :--- |
| 1 | **强制 `RealTime=false` + `MotionEstimationSearchMode=0` + 速度调优（6/6）** | 拦截并强行将 `ps_server` 设置的 `RealTime=true` 钳制为 **`false`**（根除 `t=3.0s` 必然降档），同时设置隐藏属性 **`MotionEstimationSearchMode=0`**（`192×96, CacheMode=0`，替代默认 `mode=4` `320×192, CacheMode=1`）、`PrioritizeEncodingSpeedOverQuality=true`、`AllowFrameReordering=false`、`MaximizePowerEfficiency=false`、`SpatialAdaptiveQPLevel=Disable`；明确**不启用** `EnableLowLatencyRateControl` / `EncoderUsage=1` / `CBR`。 |
| 2 | **码率钳制与色彩统一** | `4K`（≥7M 像素）钳制 `AverageBitRate` / `DataRateLimits` 为 `60 / 90 Mbps`，`<4K` 为 `30 / 45 Mbps`；非零 `MaxKeyFrameInterval` 拉高至 `450`；色彩标签统一为 `ITU_R_709_2`（BT.709）。 |
| 3 | **原生零拷贝 `ScreenCaptureKit 420v`（`PICOFIX_SCK=1`）** | 拦截编码帧输入，直接替换为同显示器的原生 `ScreenCaptureKit` `420v (NV12)` `IOSurface`（`queueDepth=3`、`BT.709`、**`showsCursor=0`** 避免与 VR 端自绘光标重影）。通过非弹窗 `CGPreflightScreenCaptureAccess()` 检查权限；未授权时自动无痛回退到 Metal `BGRA → 420v` 计算着色器。 |
| 4 | **单活跃硬件编码会话（`PICOFIX_SINGLE_VT=1`）** | 返回未 `Prepare` 的 `64×64` 占位 `VTCompressionSessionRef` 给 `ps_server`（确保 `CFRelease` 等调用安全，零硬件资源占用），同时拦截并重放 `VTSessionSetProperty` / `VTSessionCopyProperty`。全进程**永远只保留 1 个真实硬件编码会话**；鼠标切到另一块屏停留 `≥80ms` 后销毁旧会话并重建新会话（实测仅 `10~30 ms`），彻底消除双会话降档锁死。 |
| 5 | **兜底 Metal `BGRA → 420v` 与冗余 pass 绕过** | 未开启录屏权限（`preflight=0`）时使用单 pass Metal compute shader 完成 `BGRA → 420v` 转换（纯 GPU 约 `0.48 ms`，端到端 `1.2~1.6 ms`）；同时提供 `PICOFIX_SKIP_PS_METAL=1` 旁路冗余 `VideoProcessMacOS` 拷贝。 |
| 6 | **关闭 debug 刷盘日志** | 动态查找并调用 `ps_base::LogWriter::SetOuputLogLevel(1)`（保留 info/error），日志量减少 99%+。 |

> 附注：**为什么 `PICOFIX_DRAIN` 默认是 `0`（关闭）？**
> 开发过程中我们实测过“检测到排队延迟升高就主动跳 1 帧排空队列”，但日志发现 `ps_server` 收到 `kVTEncodeInfo_FrameDropped` 后会主动请求 IDR 关键帧，反而引发关键帧风暴（`idr=12~14 / 5s`、`enc_ms` 反升至 `22.26 ms`）。因此默认关闭，仅保留为手动调试选项。

---

## 三、实测收益对比

测试环境：Apple M2 Max（30 核 GPU / 32 GB）、macOS `26.5.1`、PICO Connect `20.7.5` / `ps_server 2.5.7.5`、Wi-Fi 5GHz 80MHz（RTT `4.9 ms`，0 丢包）。

### 主屏 `4096×2304 @ 90fps` 演进对比

| 版本 | 方案 | 单帧编码耗时（`avg` / `min`） | 丢帧表现 |
| :--- | :--- | :--- | :--- |
| **原版 `2.5.7.5`** | BGRA + 无加速开关 + 双活跃会话 | `process_delay 32 ~ 46 ms`（峰值 `92 ms`） | **33% ~ 64.5%**（数千次 `encode_failed`） |
| `v3.2` | BGRA + 速度开关 + 焦点仲裁 | `proc 20.50 ms`（min `13 ms`） | `10.13%` |
| `v4.0` | Metal `BGRA → 420v` | 快档 `11.6 ~ 14.2 ms` / 慢档 `22.5 ms` | 快档 `2.9%` / 慢档 `13.9%` |
| `v5.1` | Metal `420v` + 严格互斥仲裁 | 快档 `11.4 ~ 12.7 ms` / 慢档 `16.2 ~ 19.6 ms` | 快档 `~0.3%` / 慢档 `~9.5/s` |
| `v5.2` | 零拷贝 `SCK 420v` + 严格互斥 | 快档 `11.37 ~ 13.60 ms`（min `9.36 ms`）/ 慢档 `~20.5 ms` | 快档 `~0.17%` / 慢档 `~10%` |
| **`v5.6`（当前）** | **`RealTime=false` + `me=0` + `SCK 420v` + `single_vt`** | **全程稳压 `9.74 ~ 10.15 ms`（min `8.60 ms`，`45~56.8 Mbps` 0 掉档）** | **`0% ~ 0.26%`（整段仅 3 次 `encode_failed`）** |

### 内置屏 `3072×1984 @ 90fps` 对比

| 版本 | `enc_ms avg` | `enc_ms min` | 说明 |
| :--- | :---: | :---: | :--- |
| `v5.2`（双活跃会话） | `25.90 ~ 27.54 ms` | `16.17 ~ 17.43 ms` | 被 `VTEncoderXPCService` 打进慢档 |
| `v5.3 / v5.4`（`single_vt=1`） | `8.39 ~ 9.52 ms` | `7.51 ~ 7.64 ms` | 提速 > 3 倍（偶发 13.9 ms 慢档） |
| **`v5.6`（+ `RealTime=false` + `me=0`）** | **`7.22 ~ 7.51 ms`** | **`6.04 ~ 6.51 ms`** | **0 掉档、0 主动丢帧、`pending_gap=0.024`** |

### 独立无干扰 18 秒逐秒长稳基准（纯 `VideoToolbox`，`0` 错误、`0` 掉档）

| 分辨率 | 默认 (`RealTime=YES, me=4`) | 仅 `RealTime=NO` | **`RealTime=NO + me=0`（`v5.6`）** | 相对 `90fps` 红线 (`11.11ms`) |
| :--- | :---: | :---: | :---: | :---: |
| `4096×2304 @ 90fps` | 稳态 `15.8 ms`（3s 掉档） | `12.16 ms` | **`9.61 ms`（`min=8.41`）** | **富裕 `1.50 ms`** |
| `3840×2176 @ 90fps` | 稳态 `21.0 ms`（3s 掉档） | — | **`8.78 ms`（`min=7.66`）** | **富裕 `2.33 ms`** |
| `3072×1984 @ 90fps` | 慢档 `13.9 ms` | — | **`9.05 ms`（`min=7.84`）** | **富裕 `2.06 ms`** |

*(双屏切换重建耗时：`9.5 ~ 28.9 ms`，仅 1~2 帧，防抖 `80ms`。)*

---

## 四、一键安装与使用

### 前置要求
- **已验证版本（仅保证兼容此版本）**：`PICO Connect 20.7.5` + `PICO Streaming Service 2.5.7.5`
- Apple Silicon Mac（实测 M2 Max，理论上支持 M1/M2/M3/M4 系列）
- 已安装官方 **PICO Connect**（`/Applications/PICO Connect.app`）
- Xcode Command Line Tools（用于本地编译 `libpicofix.dylib`）：
  ```zsh
  xcode-select --install
  ```

### 一键安装并启动
```zsh
git clone https://github.com/hiyasame/pico-connect-mac-fix.git
cd pico-connect-mac-fix
./install.sh
```

`install.sh` 会自动完成：
1. 检查系统架构、Xcode CLT 与已安装的 PICO Connect / PICO Streaming Service 版本与 `REGION`；
2. 本地编译并 ad-hoc 签名 `build/libpicofix.dylib`；
3. **仅克隆约 27 MB** 的 `PICO Streaming Service.app` 到 `~/Applications/PICO-Connect-Fix/streaming-service`（不复制 1 GB 的 Electron 主程序，原版保持 100% 未动）；
4. 仅对副本 `ps_server` 做一次 ad-hoc 签名（无 Hardened Runtime，使 `DYLD_INSERT_LIBRARIES` 生效）；
5. 自动卸载官方 LaunchAgent、启动隔离服务并打开未改动的官方 `PICO Connect.app`。

其他参数：
```zsh
./install.sh --dry-run     # 仅预览步骤，不做任何修改
./install.sh --build-only  # 仅编译 build/libpicofix.dylib
./install.sh --no-start    # 安装但不立即启动
./install.sh --force       # 强制重新克隆并重签 ps_server 副本
```

### 解锁零拷贝 `ScreenCaptureKit`（强烈推荐，只需一次）
首次安装后默认已配置 `PICOFIX_SCK=1`，但若未授权录屏权限，会自动安全回退到 Metal `420v`（`preflight=0`）。按以下步骤开启即可把转换耗时降到 **`0.00 ms`**：
1. 打开 **系统设置 → 隐私与安全性 → 录屏与系统录音**；
2. 点击 `+` 添加隔离副本路径：
   `~/Applications/PICO-Connect-Fix/streaming-service/Contents/MacOS/ps_server`
3. 重启隔离服务使权限生效：
   ```zsh
   launchctl kickstart -k "gui/$(id -u)/com.picoxr.streaming.swan.service.agent"
   ```
4. 运行 `~/Applications/PICO-Connect-Fix/bin/status.sh`，看到 `preflight=1` 及 `SCK FIRST_FRAME ... pixfmt=420v iosurface=1` 即生效。

### 日常管理命令
```zsh
~/Applications/PICO-Connect-Fix/bin/status.sh      # 查看运行状态与最新 PURE_ENC 延迟
~/Applications/PICO-Connect-Fix/bin/start.sh       # 切换到隔离优化版（Mac 重启后运行一次）
~/Applications/PICO-Connect-Fix/bin/restore.sh     # 切回官方原版服务
~/Applications/PICO-Connect-Fix/bin/uninstall.sh   # 恢复原版并彻底删除隔离目录
~/Applications/PICO-Connect-Fix/bin/check-env.sh   # 环境自检（只读）
```

> **提示**：macOS 重启后会自动拉起官方原版 LaunchAgent；如需继续使用优化版，重启后执行一次 `~/Applications/PICO-Connect-Fix/bin/start.sh` 即可。

---

## 五、自定义参数（可选）

新建 `~/Applications/PICO-Connect-Fix/wrapper.env` 即可覆盖默认环境变量（重装/升级不会丢失）：

```zsh
# 示例：提高 4K 码率上限到 80/110 Mbps
export PICOFIX_MAX_AVG_KBPS=80000
export PICOFIX_MAX_PEAK_KBPS=110000

# 示例：关闭 SCK 零拷贝，改用 Metal BGRA->420v
# export PICOFIX_SCK=0

# 示例：关闭单会话模式，回退到双会话严格互斥
# export PICOFIX_SINGLE_VT=0

# 示例：临时旁路全部优化（仅保留日志统计）
# export PICOFIX_DISABLE=1
```

| 环境变量 | 默认值 | 说明 |
| :--- | :---: | :--- |
| `PICOFIX_REALTIME` | `0` | `0`=强制 `RealTime=false`（根治 3 秒掉档）；`1`=保留官方 `RealTime=true` |
| `PICOFIX_ME_MODE` | `0` | `MotionEstimationSearchMode`（`0`=`192×96, CacheMode=0` 最快；`-1`=保持默认） |
| `PICOFIX_SCK` | `1`（wrapper） | 启用零拷贝 `ScreenCaptureKit 420v` |
| `PICOFIX_SCK_CURSOR` | `0` | 是否在画面中绘制系统光标（VR 端自绘，保持 `0` 防双光标） |
| `PICOFIX_SCK_DEPTH` | `3` | `SCStream` 队列深度（`2~8`） |
| `PICOFIX_SINGLE_VT` | `1` | 单活跃硬件编码会话（消除双会话降档锁死） |
| `PICOFIX_SINGLE_DEBOUNCE_MS` | `80` | 切焦点重建防抖时间（ms） |
| `PICOFIX_MAX_AVG_KBPS` / `PICOFIX_MAX_PEAK_KBPS` | `60000` / `90000` | `4K` 屏平均/峰值码率上限（kbps） |
| `PICOFIX_SEC_AVG_KBPS` / `PICOFIX_SEC_PEAK_KBPS` | `30000` / `45000` | `<4K` 屏平均/峰值码率上限（kbps） |
| `PICOFIX_MAX_RT_FPS` | `90` | `MaximumRealTimeFrameRate` |
| `PICOFIX_DISABLE_SAQP` | `1` | 禁用 `SpatialAdaptiveQPLevel` |
| `PICOFIX_DRAIN` | `0` | 队列排水实验开关（默认关闭，防 IDR 风暴） |
| `PICOFIX_LOG_LEVEL` | `1` | `ps_server` 日志级别（`1=info`, `-1=保留 debug`） |

---

## 六、目录结构

```text
pico-connect-mac-fix/
├── install.sh             # 一键编译、克隆隔离副本、安装并启动
├── Makefile               # 编译 libpicofix.dylib
├── src/picofix.m          # 核心 DYLD_INTERPOSE 钩子源码（Objective-C + Metal + SCK + VT）
├── scripts/
│   ├── start.sh           # 切换到隔离优化版
│   ├── restore.sh         # 恢复官方原版
│   ├── status.sh          # 运行状态与实时编码延迟摘要
│   ├── uninstall.sh       # 恢复并卸载
│   └── check-env.sh       # 只读环境检查
├── LICENSE                # MIT
├── README.md              # 中文文档
└── README.en.md           # English documentation
```

## 七、注意事项与排错

- **关于 TCC 麦克风弹窗**：请勿自行修改/补丁磁盘上的 `ps_server` 二进制，否则 `CDHash` 变化会反复触发 macOS TCC 权限弹窗；当 PICO Connect 同时抓取输入事件时可能造成桌面短暂无响应。本工具重复运行 `install.sh` 时若检测到 `PICO Streaming Service` 版本未变，会自动跳过重签以保持 `CDHash` 稳定。
- **PICO Connect 升级后怎么办**：重新运行 `./install.sh` 即可；脚本检测到服务版本变化会自动重新克隆并保留你的 `wrapper.env`（之后如 `preflight=0`，在系统设置里重新勾一次录屏权限即可）。
- **日志位置**：
  - 钩子统计：`~/Applications/PICO-Connect-Fix/state/logs/picofix_hook.log`
  - 服务日志：`~/Applications/PICO-Connect-Fix/state/swan/ps_server.log`

## License

[MIT](./LICENSE)
