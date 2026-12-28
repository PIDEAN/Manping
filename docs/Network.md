# 网络与 CDN（2026-10-17）

## 0.1.6 地址刷新与播放意图

在多节点模式下，请求新的播放地址时按暂停、继续、切换纯音频或临时返回列表，都可能改变播放意图。此前回调把意图变化也当作媒体已替换，丢弃已返回的地址。切换网络或代理还会取消正在进行的请求。两条路径都可能耗尽本次播放唯一的刷新机会。

现在把两个判断分开。应用先核对刷新任务、播放会话、播放器对象、已注册的本地 URL 和媒体代次，然后按最新的节点策略筛选新地址。只有需要沿用同一条读取连接时，才额外要求播放意图、轨道地址和原有传输证据都没变。网络变化时丢弃旧路由的观察记录，正在获取的新地址仍可使用。换源、关闭、主动跳转或身份校验取消后，迟到响应不能重载播放器。没有为暂停或切网增加重试次数，也没有延长原有的 28 秒或 40 秒等待上限。

用 `RelayReadRecoveryTests` 挂起刷新闭包，分别触发 10 种变化。修复前，暂停、恢复、纯音频、临时浏览、网络变化和代理模式变化都漏掉了本次重载。修复后这 6 种情况各重载一次，暂停和继续时采用返回那一刻的状态。更换媒体、主动跳转、解绑和身份取消 4 种情况均不重载。使用本地中继和模拟请求，未访问真实的播放地址或代理。下方跨节点时延和实网结果来自各节注明的早期构建。

## 为什么需要

在一台 M1 Max 的真实网络上实测：

- **主节点不可达**：B 站接口签发的主节点 `upos-sz-mirrorcosov` 连接超时。旧版只用这一个地址，mpv 会一直卡住，界面表现为“点开视频不播放”。
- **备用节点能用但从未被尝试**：接口同时给出了 Akamai 备用地址，以及多个只换 host 就能访问的 UPOS 镜像。
- **单节点速度差异大、波动也大**：华为云约 17–20 Mbps、阿里云海外约 12–67 Mbps，腾讯和华为的通用节点都不到 1 Mbps。同一节点前后两次测量可以相差 30 倍。

## 组成

| 部分 | 位置 | 作用 |
| --- | --- | --- |
| 候选与策略 | `ManpingCore/CDNCore.swift` | 主机名校验（只允许 `*.bilivideo.com`，排除 PCDN、302 和非默认端口）；只换 host、签名路径和参数原样保留；候选排序；选择、恢复和防抖规则；缓冲趋势判定；智能缓存计算 |
| 测速 | `ManpingCore/CDNProbe.swift` | 两阶段测速：初筛最多 8 个节点各 128 KB，最快 3 个再各测 1 MB；接口签发的备用地址（包括非 bilivideo 域名）按原样参与测速 |
| 多节点中继 | `ManpingCore/MediaRelay.swift` | 本机回环 HTTP 服务（仅 `127.0.0.1`，每条流用随机令牌）。媒体按 1 MB 分块，从多个节点并发拉取，按顺序交给 mpv。分块明显偏慢时向另一个节点发同样的请求，先返回的生效（对冲请求）。节点出错会冷却；403/404 冷却 2 分钟。支持 Range 和 seek；切换节点不需要重新加载播放器 |
| 节点学习与存储 | `ManpingCore/CDNStore.swift` | 自定义节点、停用节点、近期学到的节点（最多 24 个，30 天过期）、按网络环境分开保存的测速结果。不保存媒体 URL、签名或 Cookie |
| 调度 | `ManpingApp/CDNController.swift` | 播放前选节点，每秒检查缓冲健康，卡顿时恢复，网络变化时让结果作废，按需自动降画质 |
| 界面 | `ManpingApp/CDNPanel.swift`；设置 →「网络与 CDN」 | 控制条上的节点按钮（带健康指示点）；面板里有缓冲、实时速度、在用节点、卡顿次数，以及节点列表（测速结果、实时速度、手动指定、停用）、自定义节点和事件记录 |

## 规则

- **起播**：
  - 测速结果仍在有效期内时直接使用，不额外等待。
  - 没有可用结果时先做初筛。中继最多等 1.5 秒，单节点最多等 3.5 秒。初筛结束或到达上限时使用已返回的结果。
  - 开启自动选点、多节点缓冲和卡顿换节点，且音视频码率与换点条件明确时，可在初筛结束前起播。本轮至少要有两个不同的可用节点进入实际节点池，其中一个实测速率达到音视频合计码率的 1.5 倍。历史速度、已禁用或近期卡顿的节点不作为提前起播的依据。手选节点保持原有约束。
  - 换网会丢弃旧网络的测量。仍有效的播放请求可以继续使用接口签发的地址，已取消或被下一次选片取代的请求不能接管播放器。
  - 持续传输复测在后台完成后，再调整节点池。
- **上游响应**：
  - 在响应头阶段校验状态码、`Content-Range` 起止位置和内容类型；
  - 正文读到请求窗口的大小就停止，不会因节点忽略 Range 而下载整段视频；
  - 短块或范围不符的响应会换节点重试；越界请求返回 416。
- **节点池**：
  - 最多 4 个节点，优先保留速度不低于最快节点 1/4 的。
  - 多 CDN 模式下至少保留 2 个节点（第二个不低于 2 Mbps），让慢块总有已测速的节点可以对冲。
  - 合计带宽低于码率 1.5 倍时（例如 8K），按速度继续补入不低于 2 Mbps 的节点。
  - 停用的节点和最近失速的 3 个节点会暂避。
  - 池里只剩一个节点时发生卡顿，会扩充节点池，而不是暂避这个唯一的节点。
- **自动切换**：新节点至少快 15% 才切换，避免来回抖动。
- **卡顿恢复**：
  - 提前恢复：前向缓冲低于 8 秒，且连续 8 秒以上持续下降。
  - 兜底恢复：播放器明确在等待缓冲超过 2.5 秒；刚加载或刚跳转后放宽到 4.5 秒。
  - 冷却：同一节点 15 秒内不重复恢复；换到其他节点后至少间隔 7 秒。
  - 中继模式下会从节点池中暂避最慢的节点，不需要重新加载；单节点模式会在当前位置用新节点重新加载。
- **智能缓存**：
  - 预读时长 120 秒；最近 5 分钟内有卡顿时增加到 180 秒。智能缓存开启时不再以「缓存秒数」设置（默认 300 秒）为下限：实测它会让 4K 番剧把整集读进内存（约 1.4 GB）。
  - 缓存上限按码率换算，以用户设置的缓存大小为下限，最多 1.5 GB。
  - 卡顿后恢复播放前的回填等待从 1 秒增加到 3 秒；卡顿 3 次及以上时为 5 秒。
- **自动降画质**：3 分钟内卡顿 3 次，且所有节点合计带宽仍低于码率的 1.1 倍时，降一档画质，同时保留同一编码家族。自动降档不会改写用户的画质偏好；之后每 2 分钟最多再降一次。

## 实测（2026-10-17，M1 Max）

- **单元测试**：22 个，覆盖以下内容：
  - 选择策略、测速和存储；
  - 中继的完整读取、Range、节点失败冷却、对冲请求和节点中途失效；
  - 越界 416、短块重试、停用的签发节点、注销后不再拉取；
  - 响应头阶段的 Range 校验与字节上限。
- **实网吞吐**（`CDNLiveTests`，默认跳过，需要设置 `MANPING_LIVE_SAMPLE_URL` 才会运行）：

  | 轮次 | 单节点顺序读取 12 MB | 中继读取 | 中继拉取的节点 |
  | --- | --- | --- | --- |
  | 第一轮 | 18.5 Mbps | 36.2 Mbps | 只用到华为（随后修复：选节点时同步占用在途名额） |
  | 修复后 | 2.1 Mbps（网络波动） | 84.2 Mbps | 阿里海外 9 MB、华为 3 MB |

  两轮中继读出的数据都与直接读取逐字节一致。
- **App 内真实播放**（匿名账号，最高 480P）：
  - 影视飓风 4K 样片：有缓存结果时约 3 秒起播，中继峰值约 54 Mbps，几秒内整段缓冲完，0 丢帧。
  - AVC、HEVC 切换均为 VideoToolbox 硬解。AV1 在 M1 Max 上是软解，菜单里标注“软解”，默认选流不会选 AV1。
  - 跳转后立即恢复播放；手动指定节点、恢复自动都即时生效。
  - 番剧（中国奇谭）约 5 秒起播。
  - 稳定播放时，AppModel 和 PlayerModel 每秒发出的重绘信号都是 0；修复前每秒 10 次以上，这是“菜单要点好几次”的主要原因。
- **尚未测试**：4K/8K/HDR/杜比视界/120 帧需要登录（部分需要大会员）。Debug 版每次构建签名都会变，读不到钥匙串里的登录凭据，需要使用者扫码登录后再测。

## 任务 B：本地故障注入（2026-10-18）

本轮环境、离线播放、power和75轮内存结果见 [Performance.md](Performance.md)。所有App均为独立arm64 Release：

| 用途 | 源码commit | App | 主程序SHA-256 |
| --- | --- | --- | --- |
| 修前离线与8种临时故障、持续stall | `a09c87c` | `.build/task-b/app/满屏.app` | `36e2f72e8d8401c0eb024645424071ea1b64cc343a07a63fa1527a20c9dd53dd` |
| 重试预算修复后的复测 | `71124e7` | `.build/task-b/app-fixed/满屏.app` | `2f0d1bfe6436b7042c27ade8331c74ee46901de412984428d1cfc8ddca807dab` |

诊断启动强制fixture，使用 `DebugUICredentialStore` / `DebugUITransport`，不读真实钥匙串、不访问真实账号，不上报历史/进度，不调用AI。`--skip-auth` 在性能诊断中也明确接受。`Application.swift:169` 起采用accessory与quiet窗口，禁止激活且点击穿透。普通 `live_check.py` 内有osascript前置窗口，故本轮未使用；实网匿名视频、直播、睡眠唤醒、真实代理/TLS/DNS均未测。

新增 `scripts/net_fault_server.py` 是仅回环绑定的HTTP Range媒体源，不是HTTPS代理。主源绑定127.0.0.1，备用独立绑定::1；MediaRelay的origin key只取host，同host换端口/路径会去重，不能伪装成两个节点。诊断URL严格限制上述literal地址、固定媒体路径，无用户名、密码、query、fragment，不接收远端URL或重定向。

`--perf-network` 通过真实 `CDNController.prepare/attach → MediaRelay → PlayerModel.load`，不开自动测速、不启用智能缓存；预读2秒、mpv前向上限4MiB，源站按16KiB块全局限速，防止并发请求乘出无限带宽。主/备共享总速率时钟，健康总速率为素材码率的1.15倍。未调用诊断恢复函数、seek或主动reload来制造恢复；CDN恢复和relay retry/hedge都来自生产逻辑。fixture没有完整画质候选，因此**没有验证自动降档实际换流**；回环URL不可换成真实bilivideo域名，因此没有验证生产域名替换或节点测速质量。

### 判定与命令

临时故障：首次HTTP媒体请求后第5–25秒注入，App运行60秒；必须实际命中故障、干净退出、出现实际渲染帧、故障结束后三个连续1Hz样本推进且无buffering/error，最后5样本至少3个推进、最后样本无错误/缓冲。表中“恢复确认”是从故障结束到**第三个连续推进样本**，包含约2秒确认时间和1Hz采样量化，不是精确的首帧恢复瞬间。健康对照无故障恢复时延。初始“首帧”同样有约1秒量化。

```sh
python3 scripts/network_stability_check.py --app .build/task-b/app/满屏.app \
  --media .build/perf-media/testsrc2-h264-1080p30.mp4 \
  --output .build/task-b/network-single --origins single --seconds 60 --bitrate 8158613
```

| 单来源临时场景 | 故障实际命中 | 首帧s | 最长不推进s（含起播） | 恢复确认s | CDN恢复 / relay重试 | CPU均% | 结果 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| healthy | 无故障对照 | 3.036 | 3.036 | — | 0 / 0 | 14.14 | 通过 |
| latency | 10次响应头各延迟3秒 | 3.040 | 4.067 | 4.606 | 1 / 0 | 28.48 | 通过 |
| throttle | 215个低速块，约1.41Mbps，低于8.16Mbps素材 | 3.056 | 20.401 | 3.549 | 2 / 2 | 43.68 | 通过恢复，CPU升高 |
| disconnect | 21次正文发送32KiB后断开 | 3.067 | 22.665 | 5.867 | 2 / 18 | 47.00 | 通过恢复，CPU升高 |
| stall | 316次等待，故障期间不发正文 | 3.017 | 22.523 | 5.653 | 2 / 2 | 46.77 | 通过恢复，CPU升高 |
| 403 | 21个HTTP403 | 3.051 | 20.478 | 9.830 | 2 / 18 | 47.42 | 通过恢复，CPU升高 |
| 404 | 21个HTTP404 | 3.070 | 20.501 | 9.848 | 2 / 18 | 48.03 | 通过恢复，CPU升高 |
| slow-start | 779个慢启动块，速率从健康的5%渐升 | 3.053 | 7.101 | 2.525 | 1 / 0 | 29.90 | 通过 |

8轮无崩溃、外部watchdog超时或播放错误，临时故障未变成永久等待。每轮关闭后源站active_requests=0；旧Player/Surface=0，显式清空引擎池后layer=0。RSS峰值约268–290MiB，清空池后约264–287MiB，只回落约2–4MiB，没有回到冷启动水平；这不是每轮新增同等泄漏的证据，也不是资源完全回收的证明。每轮独立进程，长期内存见75轮测试。原始JSON、1Hz状态、CPU/RSS CSV在 `.build/task-b/network-single/`。

### 持续首播等待与修复

修前复现：源站从首个请求开始完全停止正文、持续90秒，App观察45秒。媒体时间始终0，没有首帧、没有Player错误、CDN恢复计数0，**未通过有界错误提示目标**。该轮附带3秒sample，CPU不用于性能对照：

```sh
python3 scripts/network_stability_check.py --app .build/task-b/app/满屏.app \
  --media .build/perf-media/testsrc2-h264-1080p30.mp4 --bitrate 8158613 \
  --output .build/task-b/persistent-before --origins single --scenarios stall \
  --seconds 45 --fault-start 0 --fault-end 90 --expect-error --sample-at 15
```

根因证据：`MediaRelay.swift:511` 的每块10轮重试，原 `hedgedFetch` 的timeout按估算吞吐计算，失败后估速减半反而扩大后续timeout，整轮可能累积到分钟级（代码推导，未实测等待数分钟）。`CDNController.swift:612` 的恢复要求duration>0，首块元数据未返回时不会进入；`Player.swift:464` 只有收到mpv end-file失败才发布错误，因而45秒观察窗内未出现提示。

`71124e7` 在 `MediaRelay.swift:515` 增加默认30秒**每块重试启动软预算**，使用ContinuousClock；到期后不再开始新一轮，backoff截断到剩余预算，最后一轮失败不再空等。保留已开始请求和hedge的原timeout，避免硬30秒切断仍在传输的慢源。不是播放器30秒报错硬保证；后续一次已开始请求仍可能跨过预算。当前Fetcher没有过程字节进展API，精确“无进展超时”和首播整体deadline仍属后续设计项，不能用这个修复宣称已覆盖。

3个新回归在 `Tests/ManpingCoreTests/CDNTests.swift:236` 起：550ms预算耗尽仅2次尝试→502且inflight/连接归零；zero预算首个200ms慢请求仍成功、原timeout≥8秒；unregister取消真实活动请求后归零且不再重试。32项CDN测试通过；修后完整 `swift test` 为 **508项、5跳过、0失败**（21.788秒）。没有改播放器渲染、代理配置或账号状态。

修前持续stall日志中的active_requests=4是旧故障服务器刻意等待正文时未检查客户端断开的handler数，不能当成App取消失败证据。`e0c713a` 给server补充断开检测及回归测试；临时8轮已有active=0，修后采用修正采集器的各轮也均为0。所有测量文本去除绝对路径、凭据头及relay随机能力URL，未提交原始产物。

修后反例不能隐去：同样持续stall观察45秒仍无首帧、无Player错误；持续403观察35秒也无错误。因此**首播有界提示目标仍未通过**，`71124e7`只修复单块重试放大，没有解决整个播放器等待。stall日志31.456秒中继连接降至0、32.468秒又变为1；403在首批10次失败后又出现新读取，35秒累计19个403。这支持上层新读取会重新获得每块预算，未完整追踪到mpv/FFmpeg具体重试函数，不把它说成已定位到某个上游源码缺陷。

| 修后持续故障，首请求起第0–90秒注入 | App观察 | 首帧 / Player错误 | 请求 / relay重试 | 关闭后活动请求 / 旧对象 | 30秒错误门禁 |
| --- | ---: | --- | ---: | --- | --- |
| stall | 45秒 | 无 / 无 | 4 / 2 | 0 / 全部0 | 未通过 |
| 403 | 35秒 | 无 / 无 | 19 / 16 | 0 / 全部0 | 未通过 |

建议下一步在Player加载会话层设计整体首播deadline并取消整个读取会话，绑定load generation，覆盖用户暂停、seek、换质、慢而持续有进展的来源；或先让fetcher暴露字节进展，做真正的无进展期限。仅加每块硬超时会误伤可用慢源，仅加每块软预算又无法阻止新读取。这涉及播放生命周期和取消语义，按任务约束留待决策，没有继续叠加未经验证的超时补丁。

修后命令（`CASE`、输出目录和参数可按下表选择；完整实际命令另存 `.build/task-b/post-runs.json`）：

```sh
python3 scripts/network_stability_check.py --app .build/task-b/app-fixed/满屏.app \
  --media .build/perf-media/testsrc2-h264-1080p30.mp4 --bitrate 8158613 \
  --output .build/task-b/persistent-after --origins single --scenarios stall \
  --seconds 45 --fault-start 0 --fault-end 90 --expect-error
python3 scripts/network_stability_check.py --app .build/task-b/app-fixed/满屏.app \
  --media .build/perf-media/testsrc2-h264-1080p30.mp4 --bitrate 8158613 \
  --output .build/task-b/transient-after --origins single --scenarios stall 403 disconnect --seconds 45
python3 scripts/network_stability_check.py --app .build/task-b/app-fixed/满屏.app \
  --media .build/perf-media/testsrc2-h264-1080p30.mp4 --bitrate 8158613 \
  --output .build/task-b/backup-after --origins backup --scenarios stall 403 404 disconnect \
  --seconds 45 --fault-start 0
```

修后临时stall/403/disconnect三轮分别4.600/5.752/4.652秒确认恢复，全部通过，关闭后active=0且旧Player/Surface/清空池后的layer=0；没有把持续故障失败替换成这些临时成功结果。

### 备用节点接管与资源

主来源从首请求开始故障0–25秒，备用来源始终健康，App观察45秒；四轮均实际命中主故障且备用交付字节数>0。不是仅配置了一个未被使用的备用地址。

| 修后双来源 | 首帧s | 最长不推进s | relay重试 / hedge | 备用实际交付bytes | CPU均% | 结果 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| 主stall | 6.175 | 6.175 | 0 / 6 | 44,990,464 | 22.20 | 通过 |
| 主403 | 3.076 | 3.076 | 1 / 0 | 52,297,728 | 19.24 | 通过 |
| 主404 | 3.057 | 3.057 | 1 / 0 | 50,479,104 | 18.06 | 通过 |
| 主断流 | 3.069 | 3.069 | 2 / 0 | 43,270,144 | 18.13 | 通过 |

四轮无播放错误或崩溃，关闭后源站活动请求0，旧Player/Surface/清空池后的layer全部0。JSON/日志/CSV在 `.build/task-b/backup-after/`。临时故障最终恢复、备用接管和资源取消均有证据，但单个来源一直失败时的首播提示仍未通过，不能合并宣布“网络稳定性全部通过”。

### 卡顿高CPU：定位到libmpv AVFoundation音频路径，未修改依赖

正式60秒单来源轮中，健康CPU均14.14%，限速/断流/stall/403/404为43.68–48.03%。另起独立profile轮，第15秒用 `sample <本次子进程pid> 3 1`；该轮CPU排除在正式对照之外。throttle在第15秒处于buffering，健康对照同一阶段正常推进。

```sh
python3 scripts/network_stability_check.py --app .build/task-b/app-fixed/满屏.app \
  --media .build/perf-media/testsrc2-h264-1080p30.mp4 --bitrate 8158613 \
  --output .build/task-b/profile-throttle --origins single --scenarios throttle \
  --seconds 45 --sample-at 15
python3 scripts/network_stability_check.py --app .build/task-b/app-fixed/满屏.app \
  --media .build/perf-media/testsrc2-h264-1080p30.mp4 --bitrate 8158613 \
  --output .build/task-b/profile-healthy --origins single --scenarios healthy \
  --seconds 30 --fault-end 15 --sample-at 15
```

3秒throttle栈中，`avfoundation event`串行队列的1196个快照持续处于执行路径；其中757个在 `AVMediaDataRequester _requestMediaDataIfReady` 分支，613个进入libmpv `__start_block_invoke`，424个在某一 `AVSampleBufferRenderSynchronizer currentTime` 分支。主线程1048/1196个快照在mach等待。健康栈全文没有上述队列/请求回调热点。这些是栈分布，**不能将1196个快照换算成100%CPU**。

本地已锁定mpv 0.41.0源码 `audio/out/ao_avfoundation.m:61–87` 的 `feed`：无PCM、非EOF时 `ao_read_data` 返回0，仅释放buffer返回；只有EOF才 `stopRequestingMediaData`。`:149` 注册的ready回调仍在；SDK说明会持续调用直到取消。`audio/out/buffer.c:124–131,189–193` 的空队列路径会返回0并将playing置false，支持回调反复取时钟/分配释放而没有可消费PCM的因果解释。该证据将主要疑点指向音频饥饿回调循环，**不支持直接归咎于SwiftUI加载动画**；也没有证明全部额外CPU都来自唯一函数。

建议独立处理libmpv的零样本供给停止/重启策略，覆盖缓冲恢复、EOF、pause、设备切换；或先做已有CoreAudio输出的受控A/B。修复涉及第三方音频回调与依赖重建、patch/lock/hash更新，超出本任务允许写入范围且有音频恢复风险，因此没有修改 `patches/`、依赖锁或默认音频后端。原始脱敏stack分别在 `.build/task-b/profile-throttle/`、`.build/task-b/profile-healthy/`。

### 工具与范围

独立服务：`python3 scripts/net_fault_server.py --media .build/perf-media/testsrc2-h264-1080p30.mp4 --scenario stall --backup --seconds 75`，只打印本次回环端点与标量计数，不提供任意路径文件服务。`network_stability_check.py` 默认跑全部8场景，可选 `--origins single|backup|both`、`--fault-start/--fault-end`、`--sample-at`；`--expect-error` 使用严格30秒Player错误门禁，持续失败例会返回1，不能因为App正常退出就视为通过。所有测量输出路径强制在 `.build/`；源站不记录请求头内容，credential_header_requests只记是否存在凭据头，本轮各次均为0（未出现该计数即0）。

`python3 scripts/net_fault_selftest.py`：9项通过（精确Range、suffix/HEAD、416、403/404与恢复、IPv6独立备用、正文断流、stall恢复、取消、参数）；`python3 scripts/diagnostic_checks_test.py`：2项通过（日志隐私/相对路径与掉帧失败传播）。Swift独立lint入口未发现；用Swift编译与完整tests、Python语法检查、`git diff --check`验收。HTTP回环实验没有覆盖真实代理隧道、TLS/CONNECT、CDN域名测速/替换、直播聊天重连和真实降画质，不能推及这些路径。

## 任务 B 第二轮：有限恢复与匿名边界（2026-10-19）

本轮从 `6b453dc` 开始了解历史，保留其后的独立 README 提交 `66a273b`。最终测试源码 `b38eb51`，arm64 Release 包 `.build/task-b-v2/final/满屏.app`，主程序 SHA-256 `b102ea1881b264abd4fff4ba679e09ed2d097f23d28e9431913303b122178b68`。MacBookPro18,2 / M1 Max、10 CPU、64 GiB，macOS 27.0.1 (26A434)、Swift 6.4；ad-hoc 签名及 44 个库/FFmpeg 输入闭包验证通过。未替换或关闭正式 Release，未操作用户窗口、鼠标或系统网络。

### 修复及可核验边界

- `cad66d0`：`PlaybackRecovery.swift:12`、`:28` 使用单调时钟；首播 16 秒尝试恢复、28 秒终止，中途无推进 6 秒尝试、40 秒终止，403/410 在 2 秒触发尝试。显式暂停冻结等待，用户 seek 新建等待，自动 reload/降质不续期；EOF 不误报，terminal/取消不可被迟到回调复活。
- `CDNController.swift:692`、`:709`：终止时取消刷新/测速、注销 Relay、停止 mpv、清 buffering，复用 `Player.error` UI；一次播放最多重新获取一次 playurl，刷新失败或相同坏 URL 仍受原期限限制。UGC/PGC closure 分别在 `AppModel.swift:1872`、`PGCPlaybackModel.swift:259` 校验 generation/身份/播放器，关闭、换视频/P 和取消不会让旧结果重新加载。
- direct 模式使用有限候选序列，同主机不同签名也视为不同 URL，能遍历第三候选，不把失败候选放回队列；Relay 视频/音频/替换 URL 共享同一个 `RelayRetryBudget`。默认 45 秒累计失败传输/退避区间，重叠失败只计一次，健康播放年龄不扣预算，新 range 不获得新预算。定义在 `PlaybackRecovery.swift:72`，由 `CDNController.swift:98`、`:726` 持有并传递。
- `b38eb51`：已知单路音频 403/410 优先于视频进展；视频继续播放不能把等待不断清零。新增三项 policy 测试和一项真实 Relay 双 source 回环测试，确认视频成功不清除音频过期状态，只有该音频 source 成功才清零。这一细分依据代码复核与单测，未单独做双流 App 故障实播。
- `b8071e3`、`d933e86`：直播重连最多 8 次，退避 1/2/4/8/16/16/16/16 秒；第 9 次请求进入终态，停止 watchdog、加载与播放器。非终态只有连续健康推进 20 秒才清重试，暂停、卡住或采样间隔超过 2.5 秒会打断窗口；终态不能被健康 tick 或“下播→开播”消息复活，手动刷新/换质可重新开始。见 `LiveReconnectBudget.swift:3`、`LivePlaybackModel.swift:261`、`:349`。直播错误循环依靠单测和代码复核，回环点播矩阵不等于直播聊天重连实测。

### 匿名实网尝试：安全门禁通过，播放未完成

匿名路径使用独立 `BiliService`，`DenyCredentialStore` 无任何真实存储；`GETOnlyAuditedTransport` 只允许固定 host/path/query/header 的公开 GET，拒绝账号 Cookie、Authorization、body 和重定向，剥离响应 Set-Cookie。外壳保持 fixture，`AppModel.swift:1619` 跳过 progress reporter/watch activity/system media 启动；直播只运行媒体，不启动 chat/WebSocket/心跳。AI 使用内存 fixture，未调用付费 AI。

`config=no` 本身不会关闭内置 `ytdl_hook`，媒体失败仍可能启动继承用户配置的外部提取器。`13eb526` 因此只在性能诊断引擎初始化前 fail-closed 设置 `ytdl=no`、`load-scripts=no`、`cookies=no`，初始化后实际读回三项全部为 no 才返回引擎，匿名第一条真实 API 前再次检查并记录 MEDIA 证据。普通非诊断初始化行为不变。CDN transport 同时明确 `urlCredentialStorage=nil`；原 `.ephemeral` 默认已是私有内存凭据库，此项是固化契约，不是已观测到持久 Keychain 读取。

`scripts/media_isolation_check.py` 对真实 C bridge 的 9 个 fake API 成功/失败分支通过；另一次 35 秒持续 403 的真实 quiet App 回环，收到 13 次 403 后进入终态、buffering 清零。假的 yt-dlp 控制调用成功，播放期间 helper marker 未生成；没有运行真实提取器。证据 `.build/task-b-v2/media-isolation-loopback/summary.json`。

```sh
python3 scripts/anonymous_playback_check.py --app .build/task-b-v2/final/满屏.app \
  --bvid BV1fK4y1t7hj --seconds 330 --output .build/task-b-v2/anonymous-video
python3 scripts/anonymous_playback_check.py --app .build/task-b-v2/final/满屏.app \
  --live auto --seconds 330 --output .build/task-b-v2/anonymous-live
```

| 目标 | 实际结果 | 诊断起点至关闭 s | 首帧/卡顿 | 尝试整轮 CPU % | RSS 峰 MiB | GET 数 | 凭据/非GET/拒绝 |
| --- | --- | ---: | --- | ---: | ---: | ---: | --- |
| BV1fK4y1t7hj | FAIL，transport | 60.459 | 未起播，无法统计播放卡顿 | 2.784 | 169.125 | 2 | 0/0/0 |
| 自动公开直播 | FAIL，transport | 30.490 | 未取得 room/media，无法统计 | 4.666 | 170.875 | 1 | 0/0/0 |

两次 App 退出码均为 0、无外部 watchdog 超时，runner 正确返回 1；首尾匿名身份、凭据计数及媒体隔离均通过。drain 后旧 Player/Surface/layer 均为 0。上表 CPU 是失败尝试数据，**不能代表播放 CPU**。没有完成任一 330 秒实播，不宣称实网稳定通过；固定错误分类没有保留原始 NSError/URL，不能据此断言 Bilibili 服务故障或具体 DNS/TLS 原因。没有在相同 transport 失败后盲目换 BV 重试。

API 计数只覆盖独立 service 的 API transport；CDN/mpv 走独立媒体路径，所以这不是全进程网络审计。媒体路径依据初始化选项读回、无 Cookie/凭据 fetcher 和关闭外部提取器的证据约束。日志只保存公开目标 ID 和固定标量，不保存媒体 URL、请求头、Cookie/Token。

### 指定清理条目逐项复核

| 编号 | 处理 | 有意保留及原因 |
| --- | --- | --- |
| 035 | 删除重复嵌套 DEBUG | 外层 DEBUG 保留 |
| 036 | 删除不可达 macOS 14 fallback | 部署目标 macOS 27 |
| 037 | 删除 `--ui-network-probe`/runNetworkProbe | 新故障脚本不依赖；无真实消费者 |
| 038 | 删除 stability 重复 case 3 | default 仍导航 downloads |
| 049 | 删除无引用 LiveChatModel.clear | — |
| 059 | chatEvents/chatHasBuvid 及写入限制为 DEBUG | DebugPlaybackReport 有真实读取 |
| 092 | status 去掉 Published | 保留普通诊断字段和真正的 Player.error 发布 |
| 093 | 删除 force 参数、每次失效并重算 smart cache | 保留 multiSource 变化提示；复核发现诊断原有 false 调用，未照旧审计盲删行为 |
| 095 | 删除 legacy display updates/timer 对照开关 | 默认 CVDisplayLink、render 锁、250ms idle 检查保留 |
| 096 | 删除无引用 mediaClock(at:) wrapper | mediaClock property 有真实消费者 |
| 097 | 删除只写 clockUpdated | — |
| 099 | 删除 currentPool.issued/bestKey.issued/directURLs.sample 无用参数 | — |
| 100 | 删除 CDNHealth.stalls 无用参数及两处传参 | — |
| 101 | 修正文档注释位置、重复注释和旧设置菜单名称 | 使用「更多 › 网络与节点」 |
| 108 | 慢诊断属性只在诊断模式读 | 正常时间/音频平滑时钟、cache/state/EOF、gamma/aspect 保留 |
| 110 | 删除无人消费的 Shadowsocks Stats/counters/onEvent/warmCount/currentListener | health/probe/rebuild/onRebuilt 和同步保留 |
| 115 | 删除被忽略的 SmartCachePolicy.userSeconds 传参链 | 真实 MpvRuntimePlan cacheSeconds 设置保留 |
| 116 | 删除 hosts、pick 无用参数；仅测试接口改 internal | activeConnections/connections 已有生产诊断用途，保留；原子 inflight 预留和 cooldown 保留 |
| 117 | prewarm 恒真分支简化，poolSize 固定私有 2 | 原预热/健康补池行为保留 |
| 119 | 删除无引用 CDNStore.setCustom | — |
| 120 | 删除无引用 CDNURLSessionFetcher.totalLength | 实际 contentRange 解析保留 |

这 21 项均已复核处理；表中部分字段按真实引用保留，没有未处理条目。另两项性能清理 `044`、`010` 及 CPU 实测详见 [Performance.md](Performance.md) 第二轮章节。Markdown 单测证明解析缓存复用，不代表完成真实 AI 流式 UI CPU 测量。

### 工具与本地提交

`network_stability_check.py` 现在支持 410、一次刷新 healthy/same/same-with-backup/cancel、direct 第三候选，以及音频/A-V/阶段 CPU 和媒体隔离门禁。持续错误要求从故障起点 30 秒内终态并停止 buffering/连接；中途持续 stall 可显式给 50 秒预算，包含已缓存媒体推进。瞬时故障仍要求原来的三次连续推进及最后五次中至少三次推进，最后无错误、无缓冲；不能放宽为“进程正常退出”。

`network_stability_suite.py --extended` 保留原 20 轮配置并增加 8 轮；historical before/after-reference 是旧场景标签，两轮都使用当前最终包，不混入旧二进制。三个 sample 诊断轮排除 CPU 比较。完整回归命令：

```sh
python3 scripts/network_stability_suite.py --app .build/task-b-v2/final/满屏.app \
  --media .build/perf-media/testsrc2-h264-1080p30.mp4 --bitrate 8158613 \
  --output .build/task-b-v2/network-final --extended
python3 scripts/media_isolation_check.py --self-test --output .build/<NEW_DIR>
python3 scripts/media_isolation_check.py --app <APP> --library <PINNED_LIBMPV> \
  --output .build/<NEW_DIR>
```

输出目录必须在 `.build/`；suite、匿名 runner 和隔离检查要求新目录。`--plan-only` 只生成计划，不是播放验收。未覆盖 HTTPS CONNECT、系统 DNS 故障注入、真实代理隧道、硬件切换或生产自动降质实测。

| Commit | 主要变化 | 提交后 Swift tests / skipped / failures |
| --- | --- | --- |
| cad66d0 | 首播/中途有限恢复、一次 playurl 刷新、跨读取 Relay 预算 | 516/5/0 |
| 862d289 | PGC 当前内存设置读取 | 516/5/0 |
| f3a6d34 | Markdown 有界解析缓存 | 519/5/0 |
| a197c74 | 指定网络/播放冗余清理 | 519/5/0 |
| b8071e3 | 直播重连预算与连续健康窗口 | 522/5/0 |
| 05bc07b | 匿名与音频测量 runner、28 轮计划 | 529/5/0 |
| 12e56ab | CoreAudio 两行 API 修正及 hash/lock | 529/5/0 |
| d933e86 | 直播消息不能解除重连终态 | 531/5/0 |
| 13eb526 | 诊断媒体隔离、无凭据 CDN 契约 | 531/5/0 |
| b38eb51 | 音频过期优先于视频进展 | 535/5/0 |

各 commit 提交后 `swift build`、`swift test`、`python3 scripts/privacy_check.py` 均通过，隐私 0 findings；没有 push。5 个 skip 是可选实网 CDN/API、实 FFmpeg merge、真实代理及代理 serve 测试所需环境未启用，不把它们算成实测通过。新增离线 Cbridge 自测 9 分支，源站自测 10 项，原诊断自测 2 项，Python 语法与脚本 self-test 另行验证。App 资源/二进制隐私扫描也为 0 findings。

### 最终完整矩阵：28/28，通过（同一最终包）

命令见上节，产物 `.build/task-b-v2/network-final/summary.json`；`plan_only=false`，suite 退出 0。原 20 轮全部通过：原来的 17 个通过场景无功能退化，两个持续首播 stall 和一个持续 403 的失败场景全部变为有限错误；另 8 轮扩展也通过。28 轮 App 退出码均 0，无崩溃、无外部 watchdog 超时；三个 sample 调用退出码均 0。

首帧是下一次 1Hz 观察到渲染及推进的上界，相对 App network START。表中「结束+」是源站故障结束后满足连续三次推进门禁的时间；健康轮仅沿用同一参考时刻，不表示发生故障。「新源+」从健康备用源实际首字节算起；「错误+」从源站故障开始算起。备用轮往往早于故障结束就已起播，不能把门禁时间当成精确切源延迟。

| # | 场景（名称中的数字为观察秒数） | 首帧 s | 门禁相对时间 s | 整轮 CPU % | RSS ps峰→drain MiB | 结果 |
| --- | --- | ---: | --- | ---: | ---: | --- |
| 1 | single-60-healthy | 2.049 | 结束+2.837 | 12.40 | 284.05→282.17 | PASS |
| 2 | single-60-latency | 2.052 | 结束+2.629 | 14.63 | 279.73→277.72 | PASS |
| 3 | single-60-throttle | 2.057 | 结束+3.694 | 14.60 | 275.00→272.53 | PASS |
| 4 | single-60-disconnect | 2.077 | 结束+6.840 | 15.28 | 268.19→265.78 | PASS |
| 5 | single-60-stall | 2.062 | 结束+4.757 | 15.44 | 271.27→268.83 | PASS |
| 6 | single-60-403 | 2.064 | 结束+7.740 | 15.64 | 268.50→266.56 | PASS |
| 7 | single-60-404 | 2.045 | 结束+7.742 | 15.42 | 266.61→264.12 | PASS |
| 8 | single-60-slow-start | 2.057 | 结束+2.674 | 14.22 | 280.61→278.78 | PASS |
| 9 | single-45-stall | 2.053 | 结束+4.816 | 15.96 | 253.09→251.25 | PASS |
| 10 | single-45-403 | 2.058 | 结束+7.800 | 16.71 | 251.44→249.53 | PASS |
| 11 | single-45-disconnect | 2.064 | 结束+6.751 | 16.19 | 250.05→248.17 | PASS |
| 12 | backup-45-stall | 4.115 | 结束+2.686 | 14.03 | 265.45→263.66 | PASS |
| 13 | backup-45-403 | 2.036 | 结束+2.623 | 13.84 | 276.58→274.69 | PASS |
| 14 | backup-45-404 | 2.033 | 结束+2.642 | 12.58 | 277.08→275.50 | PASS |
| 15 | backup-45-disconnect | 2.050 | 结束+2.694 | 13.26 | 277.45→275.36 | PASS |
| 16 | profile-throttle | 2.046 | 结束+3.795 | —¹ | 254.41→252.03 | PASS |
| 17 | profile-healthy | 2.042 | 结束+2.341 | —¹ | 261.33→258.98 | PASS |
| 18 | persistent-stall-before-reference | — | 错误+28.665 | —¹ | 169.81→169.25 | PASS |
| 19 | persistent-stall-after-reference | — | 错误+28.780 | 2.75 | 168.86→168.67 | PASS |
| 20 | persistent-403 | — | 错误+28.787 | 3.23 | 169.17→168.98 | PASS |
| 21 | persistent-410 | — | 错误+28.727 | 3.82 | 169.66→169.44 | PASS |
| 22 | midstream-persistent-stall | 2.049 | 错误+43.874 | 13.66 | 226.08→225.89 | PASS |
| 23 | relay-403-refresh-healthy | 4.046 | 新源+4.107 | 12.00 | 263.42→261.73 | PASS |
| 24 | relay-403-refresh-same | — | 错误+28.738 | 3.95 | 169.72→169.52 | PASS |
| 25 | relay-403-refresh-cancel | — | 错误+28.727 | 3.23 | 169.53→169.42 | PASS |
| 26 | direct-403-third | 3.099 | 新源+3.125 | 11.50 | 218.84→217.17 | PASS |
| 27 | direct-403-refresh-same-with-backup | 2.033 | 新源+3.065 | 12.22 | 219.12→217.27 | PASS |
| 28 | direct-403-backup | 2.054 | 新源+3.117 | 12.24 | 220.77→218.81 | PASS |

¹ 三个 profiling 轮 CPU 不参与性能比较。预期错误轮可在无音频/无首帧时通过有限错误门禁，它们较低的 CPU 也不能作为音频优化证据；音频有效的同代码对照见 Performance.md。

原三轮反例的错误时间分别为 28.665、28.780、28.787 秒，均小于 30 秒门禁，终态 buffering=0、Relay connections/inflight=0，持续到观察结束。中途持续 stall 在故障后 43.874 秒报错，包含故障后缓存仍可推进的时间，满足 50 秒门禁；恢复策略本身从最后有效推进起算 40 秒。

刷新到健康地址：refresh=1、reload=1、首帧 4.046 秒；刷新仍坏：不续期，28.738 秒终态；刷新取消：refresh=1、reload=0，28.727 秒终态。direct 第三候选：前两项失败、reload=2，第三项实际提供媒体，首帧 3.099 秒。第 27、28 轮分别曾在 1.001、1.026 秒采样到暂态 Player.error，随后自动重载清除，最后持续推进且无错误；通过标准允许恢复过程中的暂态错误，没有把它们描述为全程无错误。

全部 28 轮最终上游 active_requests=0，原始源站 credential_header_requests 合计 0。drain 后旧 Player、Surface、video layer 均为 0；第一次 settle 时引擎池仍保留一层是预期生产复用行为，之后显式 drain 再观察。

RSS settled→drained 在 28/28 轮均下降，但只有 0.047–1.609 MiB；drained RSS 范围为 168.672–282.172 MiB。各轮是独立进程、状态不同，不能把跨轮高低排列当成长时间内存趋势，也不能把对象为 0 等同于全部底层内存回收。上一轮长循环 vmmap/leaks 未在本轮重跑，相关未达结论仍保留。

## 第三轮审查修复与最终复验（2026-10-19）

本节更正前轮有限错误的验收证据：`first_error_s` 可以是随后清除的暂态错误，不能证明恢复策略已终止或底层传输已停止。上节历史数字保留；本轮期限以首次同时满足真实 terminal、引擎停止与源站安静的样本计算，不沿用旧错误时间作为收敛时间。

最终应用源码为 `8ee2df0000faa535b81a3d357f458329ce2c6163`，包 `.build/task-b-v3/final-v3/满屏.app`，主程序 SHA-256 `d326a50edaf437d0370a7efc18ff96f5367b50bf3677111131ce1f5aff280a60`；libmpv SHA-256 仍为 `0dbc9892072183222e42b060e852a2e1047e2b47c8b3905d905b02805c0a3624`。输入锁的 44 个库、FFmpeg/mpv 输入及 46 个最终签名哈希、arm64、依赖闭包、无 Homebrew RPATH、strict 签名和包隐私检查均通过。构建使用 Xcode 的 `DEVELOPER_DIR` 与 `MANPING_SIGN_IDENTITY=-`。

主工作区保留外部 `DemoDirector.swift`、`M8AITemplateSettingsView.swift`、`docs/media/remotion/render.mjs` 及未跟踪 `.claude/`、`docs/images/`，均未由本任务修改或暂存。新增外部 M8 文件引用尚不存在的 `AIPromptTask.title`/`Identifiable`，使主工作区构建失败。最终修复的 pre/post gates 和包构建改在 `.build/task-b-v3/isolated-source` 的干净 detached commit 源码执行，复用本地依赖缓存并禁用依赖自动更新；外部源码没有进入最终包。这里不宣称主脏工作区构建通过。临时源码在全部验证后清理，包与脱敏证据保留。

### 修复内容与可重复反例

| Commit | 变化 |
| --- | --- |
| `bd3fef9` | 公开真实 policy terminal 和单调进入时间；抽取 runner 实际消费的终态判据 |
| `642dbaf` | 首帧等待跟随实际 owning surface/window 的呈现预期；隐藏时仍要求真实媒体时间推进 |
| `879bf15` | 自动 direct 恢复遵守手动节点及 stallRecovery；刷新后按当前 policy 重新过滤；Relay 发请求前动态限制 manual host |
| `13100d0` | 诊断在既有 mpv queue 读取真实 idle/time-pos，并逐样本记录全部本地源站累计请求、字节与活动数 |
| `82a9f19` | Application 外层诊断参数白名单补齐三个新增值参数，仍由 PerformanceOptions 严格校验 |
| `8ee2df0` | 可见性恢复时用上次采样帧数建立基线，保留采样前已经呈现的唯一帧 |

F1 的呈现预期检查 owning window、hidden ancestor、miniaturized、occlusion visible 与 render active；不依赖 `NSApp.isActive`。无呈现预期时，只有 finite 且真实推进的媒体时间算健康，真实网络停滞仍按原期限终止。重新可见时必须出现相对恢复基线的新帧，此后静止封面不需要每秒新帧。Core tests 覆盖条件组合、隐藏期间新会话、恢复无新帧继续等待，以及隐藏中的真实 stall。

额外本地单帧素材由 ffprobe 确认 video `nb_frames=1`，配连续 60 秒 AAC。旧 `82a9f19` 包在 healthy origin、200,000,000 bit/s 下，首个可见采样前帧数已从 1 到 4，随后保持 4；旧逻辑吞掉该首帧，17 秒出现错误重试，28.023 秒误 terminal，当时媒体仍在 27.622 秒、缓冲 32.128 秒。修后同素材、同速率 45 秒通过：首帧 1.031 秒，帧数仍保持 4，媒体到 44.775 秒，stalls/recovery_attempts/terminal/error 全为 0。先前普通速率单帧测试有首 tick 后额外重绘，不能单独证伪此边界；原日志均保留。

F2 将自动备选限制统一为 `stallRecovery && manualHost == nil`；用户显式选择节点仍可用，关闭恢复不禁用原有初始自动选优或多源功能。受限 direct 刷新分别保持视频、音频各自的 HTTP(S) authority（host 加有效 port），同 host 不同 port 也算其他节点；只允许当前节点的新签名，不能回退到其他签发备选。await 完成后重读 policy，取消过期候选与自动探测。Relay 保留原始源列表供解除 manual 后恢复使用，但 origins/pick/launch 在实际发请求前过滤；解除或停用当前 manual 同步解除 Relay 限制。已发出的旧请求与限制生效后的新请求区分，未声称能撤回已发流量。节点判据、取消、解除限制与不可重写签名源由离线/fake fetcher tests 覆盖；下面实际受限播放使用 direct 路由。

F3 同时要求 policy/Player terminal、固定错误、buffering=0、Relay connections/inflight=0、真实 mpv idle=1、原始引擎/媒体/渲染无推进、本地 origin active=0。终态前异步收尾允许持续多个样本，预算取首次全部 quiet 的 `max(App elapsed, origin observed elapsed)`；之后任何状态复活、推进、新连接或累计请求/字节变化均失败，并至少再观察一个后继样本。unknown 证据不能通过。非 terminal 的 `terminal_elapsed_s=nan` 表示时间不可用，不参与期限统计；所有实际 terminal 时间已核查 finite 且稳定。

### 同一最终包：5 项定向与原 28 轮

| 定向 case | 观察 | 结果 |
| --- | --- | --- |
| 高速单帧 healthy | 45 秒，固定帧数 4、持续媒体推进、无 retry/terminal | PASS |
| hidden35 | slow-start 0→3 秒，观察 45 秒，首帧 36.251 秒；隐藏媒体跨度 29.6 秒 | PASS |
| hidden50/reload4 | 同故障，观察 60 秒，隐藏中换新会话，首帧 51.931 秒；隐藏媒体跨度 43.7 秒 | PASS |
| direct manual | stall 5→90 秒，观察 60 秒；same-with-backup 刷新 1、reload 1，其他 port 请求 0；故障后 42.455 秒完全收敛 | PASS |
| direct no-switch | 同上，其他 port 请求 0；故障后 42.282 秒完全收敛 | PASS |

两个隐藏 case 在隐藏末 10 次采样均持续媒体推进。它们只抑制本次诊断 fixture 自己的呈现，没有操作用户最小化、遮挡、小窗或全屏；真实多窗口条件由 Core predicate 与迁移后 owning surface 调用链覆盖，不宣称实际窗口交互实测。

原 `--extended` 计划保持 28 轮不变，使用上述同一最终包串行运行，**28/28 PASS，suite exit 0**，无并行构建或编码。全部 App exit 0、无 watchdog 超时，最终上游 active=0、credential header 计数 0，显式 drain 后旧 Player/Surface/video layer 为 0；对象归零不证明底层内存全部回收。三个 profiling case 仍排除 CPU 比较，本轮不新增性能收益结论。

| 预期终止 case | 故障后首次全部 quiet（秒） | 预算（秒） |
| --- | ---: | ---: |
| persistent-stall-before-reference | 29.847 | 30 |
| persistent-stall-after-reference | 29.871 | 30 |
| persistent-403 | 29.774 | 30 |
| persistent-410 | 29.857 | 30 |
| midstream-persistent-stall | 43.237 | 50 |
| relay-403-refresh-same | 29.839 | 30 |
| relay-403-refresh-cancel | 29.754 | 30 |

这 7 项加两个受限 direct 定向共 9 项，首次 quiet 后所有采样的累计 requests/bytes 恒定，runner 最终 origin snapshot 的 primary+backup 累计值与首 quiet 完全相等，最终 active=0；覆盖最后采样至进程退出的尾段，没有仅凭 UI 时钟停止判断收敛。

```sh
python3 scripts/network_stability_suite.py --app .build/task-b-v3/final-v3/满屏.app \
  --media .build/perf-media/testsrc2-h264-1080p30.mp4 --bitrate 8158613 \
  --output .build/<NEW_DIR> --extended
```

证据：`.build/task-b-v3/network-final-v3/summary.json`、`targeted-v3/summary.json`、`static-frame-fast-final/summary.json`、`terminal-tail-check-v3.json`、`bundle-v3-gates/provenance.json`；每项定向命令与脱敏日志均在对应目录。

中途失败没有计入最终成功轮次：初版 `final/` 首 target 2.512 秒 exit 0，但无 PERF、无 HTTP、diagnostic_complete=false；确认为 Application 外层白名单遗漏，`82a9f19` 修复后才真正实播。`final-v2/` 的四定向和旧 28 PASS 保留为旧版历史，随后高速单帧反例暴露 F1 误终止，不能充当最终交付证据；最终结果来自 `8ee2df0` 新包的完整重跑。一次临时汇总脚本误匹配 hidden 文件名导致停止，只修正汇总读取后继续，已通过的实播未重复运行。

最终代码的干净源码 pre/post：`swift build --disable-automatic-resolution --skip-update`、`swift test` 均通过，548 tests / 5 skipped / 0 failures；privacy 0 findings；Python 终态判据 12 tests 通过。5 个 skip 保持原有环境边界。未使用真实账号或钥匙串，未运行实网匿名、真实代理/TLS/DNS 故障、用户窗口交互、4K/HDR/硬件切换或长循环内存复测；这些能力不因本地矩阵通过而被宣称验证。正式包未改、未 push。

## 0.1 发布包实网匿名播放（2026-10-19）

用 `dist/release/满屏.app`（0.1）通过 `scripts/anonymous_playback_check.py` 在真实网络上匿名播放。不读钥匙串，只发审计过的公开 GET 请求，也不启动聊天、心跳或进度上报。

| 项目 | 首帧 | 卡顿 | CPU 均值 / p95 | 内存（RSS） | 审计 |
|---|---|---|---|---|---|
| 公开视频 BV1czJB6fErF，330 秒 | 1.0 秒 | 0 | 12.7% / 17.5% | 最高 348 MiB | 凭据 0、非 GET 0、拒绝 0 |
| 推荐直播间（自动选择），330 秒 | 3.0 秒 | 0 | 12.7% / 15.8% | 最高 217 MiB | 凭据 0、非 GET 0、拒绝 0 |

两项的音频输出都是 CoreAudio，结果均为 PASS。

之前两次运行失败，原因都在测试工具：
- `finger/spi` 返回的 buvid4 末尾带 base64 填充符 `==`，GET 白名单不允许 Cookie 值里有 `=`，于是拒绝了后续请求。已修复，见 d6ea3d2。现在被拒绝时只记录类别和字段名，不记录值。
- 第一次选用的视频比 330 秒短。

本机装有防火墙时，第一次运行需要先放行 App 联网。

### 公开 UP 主空间与用户搜索（2026-10-19 匿名查证）

| 能力 | 路由 | 实际能力与处理 |
| --- | --- | --- |
| 完整投稿 | `/x/space/wbi/arc/search` | WBI、设备 Cookie、`web_location=1550101` 与 `dm_img_*`；支持 pubdate/click/stow、tid 和 tlist。匿名实测 -352/HTTP 412，只有这两类错误触发备用接口。 |
| 备用投稿 | App `/x/v2/space/archive/cursor` | App 签名，无 token 要求；`vmid/order/ps/aid`，末项 `param` 为下一页 aid；仅 pubdate/click，无 tid。返回 count/item/has_next，条目使用 title/cover/param/author/length/play。 |
| 投稿关键词 | gRPC `Space/SearchArchive` | 复用 `LibraryRPCService.userVideos`；仅最新顺序，无分区能力。 |
| 资料与主页 | `card?photo=true`、`upstat`、`top/arc`、`masterpiece`、`navnum` | `card.Official` 为认证，`space.l_img` 为头图；follower/like_num/archive_count 为可选统计。匿名 upstat 空对象时隐藏播放。无置顶 -404 视为空。 |
| 合集和系列 | `seasons_series_list` | 匿名可用，`items_lists` 内含 page/seasons_list/series_list；kind 与 ID 共同标识列表。 |
| 合集明细 | Web `seasons_archives_list` | 匿名，无 App token；page_num/page_size，`sort_reverse=true/false` 由服务端完成倒序。 |
| 系列明细 | `/x/series/archives` | 匿名，pn/ps、sort=asc/desc；不在本地翻转当前页。 |
| 用户搜索 | WBI `search/type?search_type=bili_user` | 独立 order=0/fans/level、order_sort；解析顶层 level/is_upuser/official_verify/is_live/room_id/upic。视频作者优先 owner/upper，再回退顶层 mid/upic。 |

投稿 cursor 绑定完整请求条件与 provider。WBI 在翻页时遇风控会重新从 app 第一页读取，并通知页面替换列表；界面展示实际顺序和分区能力。备用选择仅保留在同一个查询的 120 秒冷却期内，重试完整列表和账号切换会清除。取消、身份、认证与解析错误不作为降级依据。全部播放使用可注入的 cursor 分页收集器，去重、限制 1000 条、防游标循环；后页失败保留已读部分，用户明确点击后才播放。

## Live interaction contracts

Live routes and anonymous diagnostics are documented in [LiveContracts.md](LiveContracts.md).
`python3 scripts/live_readonly_check.py --dry-run` inspects the separate fixed GET allowlist.
No login data is loaded and no mutation is sent by this diagnostic.


### Live UI capability boundary (Unit 3)

| 能力 | 数据来源与展示 | 生产写入状态 |
|---|---|---|
| 富弹幕、礼物聚合、上舰、SC | 现有 WebSocket 解码与有界历史；服务端 ID 回复，实际 total_coin 价值 | 展示可用；不把广播当付款凭据 |
| 发弹幕、表情、回复、样式 | 共享 Core session；身份／房间／草稿 revision 核对 | 全部 `LiveMutationGate` 默认关闭 |
| 点赞、勋章佩戴／摘下 | 通过 actor 的手动操作；点赞沿用 Core debounce | 默认关闭，明确显示暂未开放 |
| 背包／电池送礼 | 整数报价、一次性确认、原交易待核对记录 | 默认关闭；固定价格白名单与 receipt policy 为空 |
| 免费抽奖／红包 | 仅 fixture 可注入已知条件与副作用并验证 synthetic receipt | 生产条件未知，只提供官方房间链接 |
| 充值／上舰／SC／消费记录 | 手动打开官方房间或直播个人中心，并提示在页面内选择对应功能 | 不构造未核实的深链接，不自动操作 |

设置只控制展示与用户付费偏好，不会打开任何写接口。纯享模式在特效入队前丢弃，屏蔽送礼同步隐藏按钮、礼物聊天与礼物特效。Unit 3 未执行实网核对、登录、真实账号写入、App 启动或截图；离线场景与交接见 [LiveUIHandoff](LiveUIHandoff.md)。

## 2026-12-26 起播与断流回归

本轮使用 Swift Release 测试包 `60da2c4450afdb2d…` 和本地合成 1080p30 视频。两个检查回答不同的问题。

- **选点等待**由 `CDNStartupTests` 控制测速响应。合计 8 Mbps 的音视频中，12 Mbps、过慢、禁用和失败样本先返回，此时不能提前开播。第二个可用节点回报 8 Mbps 后，其他请求仍在等待，准备工作已完成。放行剩余请求后初筛和持续传输复测都完成。还检查了历史结果、超时、手选、取消、换网和切片替换。这个测试没有测量公网首帧时间。
- **实播恢复**沿用 `scripts/network_stability_suite.py --extended`，通过真实播放器连接回环 HTTP 服务，关闭自动测速，按诊断配置限制预读。28 项全部通过，其中 21 项恢复播放，7 项按预期停止。正常链路约每秒采样一次，首次观测到渲染推进为 2.126 秒，计时从选点之后开始。

| 故障 | 检查结果 |
| --- | --- |
| 临时限速、断连、停滞 | 60 秒单源用例在故障结束后分别用 3.706、6.778、4.779 秒达到连续三次推进 |
| 单源临时 403、404 | 60 秒用例分别用 7.758、7.645 秒达到同一恢复条件，期间可见缓冲 |
| 有备用节点的停滞、403、404、断连 | 四次都实际从备用节点收到数据，未记录到卡顿 |
| 签发地址刷新 | 刷到可用地址后恢复。刷新取消时没有重新加载。直连的第三节点与备用地址都经过验证 |
| 持续故障 | 起播停滞两次、403、410、刷新原地址和刷新取消共六次，在 29.344–29.770 秒内完全停止，预算 30 秒。播放中持续停滞为 44.141 秒，预算 50 秒 |

逐项检查了退出状态、媒体隔离、源站未收到凭据头、退出后无活跃请求，以及清空引擎池后旧播放器、界面和渲染层的弱引用。持续故障还要求到达终止状态后流量和请求数不再增加，直至进程退出。原始数据只在本机 `.build/polish/network/` 和 `.build/polish/verified-network-28.json`。使用上节命令替换测试包和输出目录即可复测。未接入真实代理、DNS 故障或公网限速。

另用同一包跑了 5 个定向场景，合计 33 项中 24 项持续播放、9 项按预期停止，逐项核对的退出状态和流量均通过。

| 定向场景 | 实测 |
| --- | --- |
| 高速单帧视频和连续 AAC 音轨 | 首次采到画面为 1.036 秒，帧计数保持 4，媒体时间推进到 45.437 秒，没有触发缓冲恢复 |
| 只隐藏测试程序的画面 35 秒 | 36.127 秒采到首帧，此后继续播放 |
| 隐藏 50 秒并在第 4 秒重新加载 | 记录到两个播放会话，51.210 秒采到新画面 |
| 手动选点或关闭自动换点后，直连节点持续失速 | 两项均刷新和重载各 1 次，对其他端口请求数为 0。故障后分别用 43.950、42.757 秒完成终止，预算 50 秒 |

隐藏测试仅控制本进程视频层的呈现，不操作桌面上其他窗口。结果在 `.build/polish/targeted/`，尾段检查在 `.build/polish/verified-network-33.json`。

### 高延迟下有流量但播放时钟停止

更新 libmpv 后，用同一组 28 个场景复查。27 项通过，`single-60-latency` 失败。第 5 至 25 秒每次请求延迟 3 秒，媒体时间停在 11.100 秒，音频时间停在 11.168 秒。中继上游下载量重新增长，播放器一直在等缓冲，没有报错，也没有重载。第 59.021 秒由超时保护终止。相同设置在上一轮曾通过。原始失败记录在 `.build/polish/network-final/02-single-60-latency/`，仅凭上游字节数无法确定失败发生在传输、读取还是解复用环节。

现在分别记录上游获取量和当前视频、音频地址成功向本机客户端发出的 GET 正文量。后者不包括 HEAD 和预取，也不代表 mpv 已经解码。只有本次播放确实推进过，已有重试保留了原读取，后续持续等待缓冲、前向缓存读数为零、媒体时间和弹幕时钟均不动，才考察下游发送量。至少两次增长跨越 1.5 秒、合计不少于三个分块后，允许从当前位置重新打开一次相同的中继地址。沿用旧缓存、重试预算和看门狗，重新打开时的归零、回跳和旧画面不算恢复。

- 不为直连、手选节点、禁用自动恢复、用户暂停或浏览暂停的会话重建。替换、跳转和关闭会清除待判定状态。此版本刷新时清除观测，后续的同址复用条件见下文。刷新取消或失败不会借此重新打开旧地址。
- `CDNStartupTests`、`CDNTests`、`PlaybackProgressTests`、`PlaybackRecoveryTests`、`RelayReadRecoveryTests` 共 70 项通过。包括真实回环分段请求的正文计数、受控的故障时间序列、拒绝错误触发及重建后没有进展时仍按原时限结束。定时器采样来自受控输入，不能据此推断实播中实际触发了重建。
- 实播日志的 `relay_delivered_bytes` 和 `relay_read_reloads` 用于区分自然恢复和本次新增的读取重建。

相同的 60 秒高延迟场景在修复版 `aa6af40ee021e2f9…` 上连续重跑三轮。都收到超过 50 MiB 下游正文，故障结束后分别用 2.574、2.668、2.679 秒达到连续三次媒体推进。三轮的上游重试、额外重建计数均为 0，没有重现原来的连续请求失败。它们只证明这三次可以自然恢复。日志在 `.build/polish/latency-repeat/`。

复查日志时还发现，未到终态时 `terminal_elapsed_s` 的默认值被当成整数传给浮点格式化，写成了 `nan`。该字段仅在终态用于判定。修正了参数类型、将累计流量按 64 位数记录，并在终态检查中拒绝非有限时间，包括首次安静停止后的观察样本。正在旧程序上启动的完整矩阵于首个健康用例中止，保留在 `.build/polish/interrupted-prior-to-diagnostic-fix/`，未计入完成的用例。

### 截图优化前的网络回归（2026-12-27）

主程序 SHA-256 前缀 `c5df6e34ec1b4927`。使用同一主程序 UUID 的独立测试包 `polished2.app`，运行 28 项扩展矩阵和 5 项定向场景。24 项持续播放，9 项在指定时间内停止，33 项全部通过。复查了全部 1,547 个采样点的时间和字节计数，使用针对异常时间加严后的终态判据重放，33 项判定一致。

| 场景 | 实测 |
| --- | --- |
| 健康单源 | 在选点后的第 2.191 秒采到画面推进，60 秒窗口内没有进入缓冲 |
| 临时高延迟、限速、断连和停滞 | 60 秒单源测试在故障结束后分别用 3.583、3.246、7.683、4.558 秒达到连续三次推进 |
| 临时 403 和 404 | 同一判据下分别为 7.663 和 7.706 秒 |
| 有备用节点的 4 种故障 | 每次都收到备用节点的正文，没有记录到卡顿 |
| 起播持续失败、播放中断流 | 6 次起播失败在 29.325–29.659 秒内停止，预算 30 秒。播放中断流在 44.181 秒后停止，预算 50 秒 |
| 单张视频帧配连续 AAC | 45 秒测试中媒体时间推进到 44.605 秒，画面计数最大为 4，没有重载 |
| 隐藏 35 秒、隐藏 50 秒且中途换片 | 分别在 36.043、51.323 秒采到新画面，继续播放 |
| 直连手选、关闭换点 | 均只刷新一次地址，没有向备用地址发请求，分别在 42.593、42.936 秒后停止，预算 50 秒 |

没有发现终态稳定后仍新增的请求或流量。源站未收到 Cookie 或 Authorization，退出后无活动请求。清空复用池后，旧播放器、视频表面和渲染层的弱引用计数都为 0。该组 33 项没有触发额外读取重建。原始文件位于本机 `.build/polish/network-delivery/`、`targeted-delivery/` 和 `verified-delivery-network-33.json`。

### 组合故障与实际读取重建

另在健康的本地机器上增加两组组合故障。沿用上面的单源延迟配置，当源站送出 13 MiB 后，再在 4 秒内对新请求返回 404，或对传输中的连接主动断开。分别观测到 5 次失败响应、6 次断连。故障窗口结束后 7.436、7.458 秒达到连续三次推进，两次都没有触发额外的读取重建。见 `.build/polish/mixed-latency/`。

为了让真实播放器在下游持续收到字节时确实耗尽可播放数据，另取同一条本地 1080p30 素材，无损封装为 MPEG-TS。在约 12 MiB 处沿 188 字节边界插入约 16 MiB 的标准空包。FFmpeg `-c copy -f framehash -hash sha256` 生成的完整音视频包列表在插入前后逐字节相同，包括时间戳和内容哈希。回环源站使用 `healthy`，按 8,158,613 bps 配置脚本的发送节奏。此处停顿来自测试流中的空包。

- 不插空包时播放正常，零重载。首次带空包测试时媒体时间停在 11.755 秒。原重试后，成功发送的正文数继续增加。第 25.292 秒实测重建 1 次，第 29.321 秒重新观测到媒体推进，第 31.331 秒不再缓冲，音视频继续播放。退出时旧对象计数为零。
- 同一条带空包素材在重建修复前的程序上也可自行恢复。重建会多次从本机缓存读取相同内容。第一次测试中，源站实际送出 71,004,608 字节，中继向本机播放器累计发送 136,839,364 字节。不能将后者作为公网流量或解码进度。
- 该输入可覆盖真实读取重建和重新起播，未重现首次异常的底层原因。测试材料和逐秒记录在 `.build/polish/ts-underflow/`。复查时只使用本地合成或已获授权的输入。

两版各跑 3 次，使用相同的带空包素材、码率、窗口和 60 秒观察时长。旧版取已经修复 libmpv 同步对象、尚未引入读取重建的版本。

| 指标（三轮中位数） | 修复前 | 修复后 |
| --- | ---: | ---: |
| 媒体时间最长不推进 | 15.264 秒 | 13.107 秒 |
| 从开始停顿到音视频连续恢复 | 15.263 秒 | 15.116 秒 |
| 窗口结束时的媒体时间 | 41.788 秒 | 42.888 秒 |
| 源站请求 | 70 次 | 71 次 |
| 源站发送 | 67.122 MiB | 67.715 MiB |

音视频连续恢复从首次缓冲且时钟不动算起，取其后连续三个无错误、无缓冲、媒体和画面均推进且音频时间递增的样本中的第一个。媒体时间有时会在重新开始缓冲前短暂前进，所以两个指标不能互换。第二行的差小于约一秒的采样间隔，不足以确认可感知的等待缩短。新版本三轮都重建了一次。另把空包量扩大至约 96 MiB，确认音视频包列表仍完全一致，播放中只重建一次，第 56.069 秒进入终态，第 57.254 秒达到稳定停止，直到 70 秒结束没有继续加载。该项从预定的第 12 秒计，满足原 50 秒预算。

复测方法如下。使用 `performance_check.py` 生成的本地 65 秒 1080p30 H.264/AAC 测试片，`APP` 为测试包，`OUT` 为新的 `.build` 子目录，`FF` 指向包内 FFmpeg。对照组使用 `plain.ts`，重复时更换输出目录。

```sh
mkdir -p "$OUT"
"$FF" -nostdin -v error -i .build/perf-media/testsrc2-h264-1080p30.mp4 \
  -map 0:v:0 -map 0:a:0 -c copy -muxdelay 0 -muxpreload 0 -f mpegts "$OUT/plain.ts"
python3 - "$OUT" <<'PY'
import sys
from pathlib import Path
root = Path(sys.argv[1])
data = (root / "plain.ts").read_bytes()
assert len(data) % 188 == 0 and all(data[i] == 0x47 for i in range(0, len(data), 188))
at = (12 << 20) // 188 * 188
null = bytes.fromhex("47 1f ff 10") + bytes([255]) * 184
padding = null * ((16 << 20) // 188)
(root / "padded.ts").write_bytes(data[:at] + padding + data[at:])
PY
for input in plain padded; do
  "$FF" -nostdin -v error -i "$OUT/$input.ts" -map 0:v:0 -map 0:a:0 \
    -c copy -f framehash -hash sha256 "$OUT/$input.framehash"
done
cmp "$OUT/plain.framehash" "$OUT/padded.framehash" || exit 1
python3 scripts/network_stability_check.py --app "$APP" --media "$OUT/padded.ts" \
  --output "$OUT/with-fill" --scenarios healthy --origins single --seconds 60 --bitrate 8158613
```

### 同址复用前的 33 项回环复测（2026-12-27）

主程序 SHA-256 前缀 `fdd9723f257bc2c5`，隔离副本 `polished5.app`。28 个扩展场景和 5 项定向检查均通过。24 项继续播放，9 项在故障持续时按预期终止。总计 1,544 个播放采样，复核了时间与流量值、终止顺序、节点规则和关闭后的状态，再逐项重算终止判定。全部 33 项与原始记录一致。没有测试进程超时。

- 原来出现过停止推进的单源高延迟用例，本次恢复指标为 3.496 秒，进程内中继实际发送 53,477,376 字节，没有额外重载。此轮 33 项均未触发额外重读。该分支另由前节的 MPEG-TS 空包实验验证。
- 仅一个视频帧的音视频样本正常推进。隐藏 35 秒及 50 秒后，分别在第 36.078 和 51.394 秒检测到首帧，未把隐藏期当作可见播放卡死。
- 直接播放且手选节点、禁止切换时，持续停流分别在故障后 42.169 和 43.057 秒结束，预算 50 秒。其余 7 个预期终止场景也在各自预算内，未放宽判据。

这些是本机故障注入结果。未操作真实账户、真实代理或地区限制内容。报告位于 `.build/polish/network-picture/`、`targeted-picture/` 和 `picture-all-verify.log`。

## 同址刷新和分轨播放（2026-12-27）

前面的 MPEG-TS 实验只测试了没有地址刷新回调的恢复路径。实际 UGC 和 PGC 会先重新请求播放地址。早期版本即使拿到完全相同的地址，也会重新注册本机中继、撤销旧地址，已读缓存随之丢弃。新版本保留这一次刷新及播放身份校验，并在符合以下条件时继续原来的读取。

- 视频和可选音频的完整流信息、签发的主地址、所有备用地址及顺序都相同。签名和查询参数逐字节比较。播放条目、播放意图、本机地址、自动恢复设置也必须仍然匹配。
- 本轮已成功播放，随后处于缓冲状态，已知前向缓存为零，媒体时间和弹幕时钟均不前进。中途退出缓冲再进入也会使先前观测失效。
- 视频有多次成功的 GET 正文发送，累计至少 3 个分块，跨越至少 1.5 秒，增长间隔及最近一次增长距判定均不超过 2.5 秒。独立音频需另行满足相同条件，或已有成功的正文发送且整个音频仍在本地缓存。预取和 HEAD 不计入发送量。
- 各轨道都未过期、未耗尽传输预算，最近 6 秒没有记录到传输故障。直连、手选节点、禁用自动恢复、暂停、取消、加载失败和身份不符均不复用。正常刷新得到变化的地址时，仍按原策略重新选取。
- 保留原注册时 `relay_preserved_refreshes` 递增。刷新成功后重新积累进度证据，持续停滞才允许重新打开一次原来的本地读取。不会延长首播 28 秒或中途 40 秒的看门狗，也不会重置传输预算。自动重开后必须真正超过原播放位置。

### 同一输入的交替对照

使用前述带 16 MiB 空包的本地 1080p30 音视频样本，命令再加 `--refresh same`。比较主程序 `04a1da459341a729` 和 `992875b2ba8a123f`，其余 45 个二进制文件逐字节相同。每次独立启动、单源、60 秒、8,158,613 bps，三对顺序为旧新、新旧、旧新。起点取播放后首次处于缓冲且媒体未推进的样本，结束取刷新后连续三个成功样本的第一个。每次均要求无错误、退出缓冲、媒体时间超过停顿点、音频时间递增、引擎和渲染均推进。采样约每秒一次。

| 从停顿到连续播放 | 原版刷新行为 | 保留同址读取 |
| --- | ---: | ---: |
| 第 1 组 | 33.835 秒 | 13.352 秒 |
| 第 2 组 | 35.967 秒 | 14.400 秒 |
| 第 3 组 | 33.876 秒 | 13.316 秒 |
| 中位数 | 33.876 秒 | 13.352 秒 |

新版三次都保留了原注册，之后各重开一次本机读取。旧版三次在刷新时正文计数都归零。等待中位数缩短 20.524 秒（60.6%）。60 秒结束时的播放位置中位数从 22.988 秒变为 42.621 秒，源站发送量从 67.524 MiB 变为 67.465 MiB。按各次采样累加的本机中继正文约从 111.4 MiB 变为 129.5 MiB，计数器归零可能漏掉两次采样之间的传输。进程 CPU 均值的中位数从 16.03% 升到 25.10%，包含启动和收尾。两组实际播放时长不同，不能据此推断稳态播放功耗。

这是构造的本地长停顿，无法推算日常播放或公网的平均等待时间。原始日志位于 `.build/polish/flow7-extended/` 的 `old1` 至 `new3` 子目录，汇总为 `compare-recovery.json`。

### 分轨、取消和终止

本组共 30 次独立运行、1,793 次采样。3 次是前一版的对照，新包占 27 次、1,616 个采样。共 16 次分轨运行。11 次命中同址复用，2 次预期终止，其余均在观察结束前恢复或正常推进。逐项复核后，所有源站均已停止活动，均未收到 Cookie 或 Authorization。清空复用池后，旧播放器、视频表面、视频层和渲染层引用计数均为 0。核对结果见 `flow7-extended/verified-extended.json`。

- 将 H.264 和 AAC 分为两条独立的 fMP4 轨道，在视频第六段后加入 16 MiB 的 `free` box，修正 `sidx` 长度。加入前后 FFmpeg 的完整包列表与时间戳完全一致。音轨为 1,060,435 字节，两个源站分别计量。恢复还要求最后五个采样中有连续三个音频时间、引擎和渲染都推进。
- 同一包自动恢复三次的等待分别为 13.275、12.243、12.352 秒，音频源都只发送一遍。关闭自动切换两次为 27.698、28.673 秒，音频源各发送两遍。这里比较的是两种设置。增至 40 MiB 填充后等待 37.849 秒，仍能恢复。正常分轨播放未发起刷新。
- 手动节点、音轨未能完整驻留且没有持续正文、签发地址改变或增加备用地址时均未复用。取消刷新未引起重读。两个停顿共用同一次额外重读额度，第二段在第 58.655 秒恢复。持续约 96 MiB 的空包流第 56.003 秒进入终态，第 57.451 秒停止活动，距故障起点 45.350 秒，预算 50 秒。
- 仅让音频源故障。起播阶段停流 19 秒、带 12 MiB 填充的音频在第 4 至 22 秒停流，均恢复音画同步推进，未保留原注册。音频持续返回 403 时，视频源保持正常，音频源首次请求后 28.648 秒内播放器和请求都停止，符合 30 秒预算。该场景没有成功获取音频正文。

下列命令使用上述本地测试片及包内 FFmpeg，`OUT` 指向 `.build` 下尚未创建的目录。脚本仅适用于此处的 FFmpeg 分段格式。分轨模式默认只对视频注入故障。使用 `--fault-track audio` 时，以音频源的首次请求校准时间。

```sh
set -e
IN=.build/perf-media/testsrc2-h264-1080p30.mp4
mkdir "$OUT"
for track in v a; do
  "$FF" -nostdin -v error -n -i "$IN" -map "0:$track:0" -c copy \
    -movflags +dash+empty_moov+default_base_moof+skip_trailer+global_sidx \
    -frag_duration 2000000 -f mp4 "$OUT/$track.m4s"
done
python3 - "$OUT" <<'PY'
import struct, sys
from pathlib import Path
out = Path(sys.argv[1])
data = bytearray((out / "v.m4s").read_bytes())
moof, sidx, pos = [], [], 0
while pos < len(data):
    size, kind = struct.unpack_from(">I4s", data, pos)
    assert 8 <= size <= len(data) - pos
    if kind == b"moof": moof.append(pos)
    if kind == b"sidx": sidx.append(pos)
    pos += size
assert len(sidx) == 1 and data[sidx[0]+8] == 1 and len(moof) > 6
ref = sidx[0] + 40 + 5 * 12
length, = struct.unpack_from(">I", data, ref)
assert moof[5] + length == moof[6]
extra = (struct.pack(">I4s", 1024, b"free") + bytes(1016)) * 16384
struct.pack_into(">I", data, ref, length + len(extra))
data[moof[6]:moof[6]] = extra
(out / "gap.m4s").write_bytes(data)
PY
for track in v gap; do
  "$FF" -nostdin -v error -i "$OUT/$track.m4s" -map 0 -c copy \
    -f framehash -hash sha256 "$OUT/$track.framehash"
done
cmp "$OUT/v.framehash" "$OUT/gap.framehash"
python3 scripts/network_stability_check.py --app "$APP" --origins single \
  --media "$OUT/gap.m4s" --audio-media "$OUT/a.m4s" --bitrate 8158613 \
  --scenarios healthy --refresh same --seconds 62 --output "$OUT/refresh"
python3 scripts/network_stability_check.py --app "$APP" --origins single \
  --media "$OUT/v.m4s" --audio-media "$OUT/a.m4s" --bitrate 8158613 \
  --fault-track audio --fault-start 0 --fault-end 90 --scenarios 403 \
  --refresh same --expect-error --error-budget 30 --seconds 40 --output "$OUT/expired"
```

## 时间轴修复后的网络复测

2026-12-27，交付包主程序 SHA-256 前缀 `1f23dd66ca37f278`，隔离进程使用 `polished8.app`。以本机 HTTP 服务注入延迟、限速、短暂和持续断连、停流、鉴权错误、备用节点及刷新。所有读写都使用本地生成的测试媒体和隔离数据。

### 起播、隐藏与故障停止

28 项扩展测试及 5 项定向测试均满足各自预期。24 项继续播放，9 项按故障预算停止。逐条复核 1,544 次采样，包括媒体进度、隐藏窗口、节点规则、终态顺序、字节计数和关闭后的活动请求，重新计算的 33 项终态与初次判定一致。没有测试进程超时。

- 单源正常环境中首次观察到渲染推进为 2.200 秒。高延迟用例的 `post_fault_sustained_progress_s` 为 2.782 秒，中继累计向播放器发送 53,477,376 字节。这 33 项均未触发额外的中继重读。
- 仅 1 帧视频和 60 秒音频的样本持续推进。前 35 秒隐藏画面、前 50 秒隐藏并在第 4 秒重载，两次分别在第 36.991、51.475 秒检测到首帧。
- 直连时手选和禁止换节点两项均保留原策略，在持续停流后分别用 44.039、43.158 秒确认停止，上限 50 秒。
- 离 30 秒判据最近的一次为开播即持续停流。第 28.036 秒引擎及恢复策略已进入失败状态。第 28.896 秒的取样中，源站活动请求为 0，已发布的中继快照仍为 1 条连接。第 29.927 秒的取样中该值为 0，之后没有新流量。按较晚的观察时间扣除故障起点，首次确认停止为 29.859 秒，只余约 141 毫秒。监控每秒更新一次中继快照，另一处按约 1 秒间隔读取。这里给出的是观察时刻，无法精确确定连接实际关闭时刻。判定仍使用完整收尾时间。

本机记录在 `.build/polish/network-flow8/`、`targeted-flow8/`、`flow8-all-verify.log` 和 `verified-flow8-network-33.json`。

### 交付包的同址刷新对照

沿用前节的 1080p30 MPEG-TS、16 MiB 空包、单源 60 秒、`--refresh same` 和连续三次音视频推进的判据。对照为支持加载期暂停修复、尚未保留同址读取的 `polished6.app`，本版为 `polished8.app`，两者均为本地临时签名应用的隔离运行副本。以旧新、新旧、旧新的顺序交替运行。数据只描述两份完整构建在这个故障下的表现。

| 从首次停顿到连续推进 | 旧版 | 交付版 |
| --- | ---: | ---: |
| 第 1 组 | 32.510 秒 | 13.241 秒 |
| 第 2 组 | 33.530 秒 | 13.299 秒 |
| 第 3 组 | 35.217 秒 | 13.300 秒 |
| 中位数 | 33.530 秒 | 13.299 秒 |

三对等待都缩短，中位数相差 20.231 秒（60.3%）。起播时首次检测到画面推进的中位数分别为 3.100、3.110 秒。这次提升集中在中途停顿恢复。旧版每次刷新都重置本地发送计数。交付版三次保留原注册，随后各重开一次读取，计数没有回退。60 秒内媒体推进的中位数从 23.521 秒增加到 42.621 秒。

源站发送量的中位数为 67.290、67.418 MiB。本机中继发给播放器的正文按采样点累加约为 111.444、130.500 MiB，计数归零时可能漏算部分流量。进程平均 CPU 的中位数从 16.94% 增至 24.24%。各轮有效播放时长不同，不能用该数值推算持续播放时的能耗或日常公网的提速比例。报告在 `.build/polish/flow8-extended/compare-recovery.json` 和同目录下的 6 组原始记录。

### 换源、取消和独立音频

扩展检查共 30 次进程启动、1,795 个样本。其中 3 次为上一节中的旧版对照，27 次使用本版，获得 1,617 个样本。含 16 次分轨播放。11 次符合保留同址读取的条件，2 次按预期终止，所有进程均在时限内结束。关闭后再次核对播放器、视频表面、各层引用和每个测试源的活动请求，计数都为 0。各源均未收到 Cookie 或 Authorization。逐项记录见 `flow8-extended/verified-extended.json`。

- 相同 fMP4 视频分轨插入 16 MiB 填充。选择自动节点三次，等待 13.193、13.215、14.354 秒，三个音频源各传输 1,060,435 字节。关闭自动切换两次，等待 28.606、28.559 秒，各传输 2,120,870 字节。以上是同一包的两种设置。加至 40 MiB 时等待 37.798 秒，最后恢复。
- 原地址改变、备用地址列表变化、手选节点和音频缓存不完整时均未保留旧读取。取消刷新时没有触发额外的重读。两次停顿合计仅动用一次重读，第二次在第 58.418 秒再次确认连续推进。持续空包流在故障后 45.346 秒确认终止，预算 50 秒。
- 只让音频源在开播时停流或播放中途卡住，两项分别在第 23.430、36.003 秒起恢复连续推进。音频源持续返回 403 时，故障后 28.530 秒确认停止，预算 30 秒。恢复案例均核对音频时间戳与渲染推进。音频时间戳可排除部分假恢复，无法证明人耳实际听到的音画同步。

此外，按上文的命令从本地输入重新生成分轨，正常同址刷新的样本与持续音频 403 的样本均通过，记录在 `av-reproduction8/`。该复现实验未计入上述 30 次。
