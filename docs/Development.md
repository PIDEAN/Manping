# 开发者文档

原生 Apple Silicon 应用，目标 macOS 27。界面和业务以 BiliCopilot `896a06290ba440cb17776d292dff119bbd3383d6` 为基准，BiliKernel 协议基准为 `22fdf8ca04bab384b46536b05f6524a41f83a2d4`。页面验收见 [功能对照](Parity.md)，性能结果见 [性能验收](Performance.md)，未达项和使用者复验清单见 [已知问题](KnownIssues.md)。

## 环境与源码构建

需要 Apple Silicon Mac、macOS 27、完整 Xcode 27、Python 3 和 Homebrew。Swift targets 使用 Swift 6 严格并发模式。不需要改动全局 `xcode-select`；所有命令显式指定当前构建使用的 Xcode。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift package resolve
swift build
swift test
```

`Package.resolved` 固定 Swift/gRPC/Protobuf/NIO 依赖版本。首次构建需要下载这些公开依赖；测试默认只使用 fixture 和本地 loopback，不读取真实登录凭据、不执行账号写操作、不调用付费 AI。4 个需要显式配置的实网与代理用例默认跳过。

业务代码在 `Sources/ManpingCore`，原生 AppKit/SwiftUI 页面在 `Sources/ManpingApp`，固定协议生成代码在 `Sources/BiliProtocol`。网络与身份由 `BiliService` actor 管理，UI 在 MainActor，mpv 命令、视频渲染和外部 IPC 各有独立队列。

## 开发运行与离线截图

仅运行源码时需要 libmpv；下载合并另需 FFmpeg。开发环境可以安装这些工具：

```sh
brew install mpv ffmpeg pkg-config ninja
swift run Manping
```

libmpv 通过 `dlopen` 加载，开发默认 `/opt/homebrew/lib/libmpv.2.dylib`，可用 `MANPING_MPV_LIBRARY` 指定路径；正式包优先加载自己的 `Contents/Frameworks/libmpv.2.dylib`。系统通知需从 `.app` 包运行。自定义外部 mpv/libmpv/画质 profile 在重新打开播放器后生效。

Debug app 复用 `dist/release/满屏.app` 的运行时（先用 `python3 scripts/bundle.py` 生成），不重新编译 renderer：

```sh
python3 scripts/build_debug_app.py
scripts/live_check.sh --fixture --theme dark --wait 4 \
  --pages popular,settings,article:cv100 --video BV1xx411c7mD --pgc ep837204 \
  --output docs/screenshots/local-fixture
```

使用 `--in-app-snapshot` 时会先检查 Debug 包签名与源码指纹。应用自己绘制视图，不申请屏幕录制，但可能缺失播放器画面、弹窗和材质效果，甚至得到整张单色的全屏图。它适合快查文字与普通布局。核对播放器和直播时，请用下列命令抓取测试进程拥有的窗口。它使用本地样本，不激活窗口，不操作其他应用。

```sh
python3 scripts/live_check.py --fixture --theme dark --wait 2.5 \
  --pages 'video:BV1xx411c7mD,pgc:ep837204' --video-tab comments \
  --app-args='--ui-quiet ' --output .build/live-private/player-check
python3 scripts/live_check.py --fixture --theme light --wait 2.5 \
  --pages 'live:5000' --app-args='--ui-quiet --ui-live-scene fullscreen' \
  --output .build/live-private/live-stage-check
```

核对报告中的标记。系统窗口截取失败时，脚本会尝试应用内快照并在名称后标出 `(in-app snapshot)`。这类结果不能作为合成画面通过的证据。即使 PNG 有效，仍需检查画面区域和预期控件。实际视频帧另以播放器的 [原尺寸截图与掉帧测试](Performance.md#2026-12-27-截图与播放连续性) 验证。

全屏自检通过播放器按钮所用的入口切换，依据 AppKit 的进入和退出完成通知计时。验证外屏时可开启前台调度，用一段持续运动的本地 24–60 fps 视频重复切换。例中的屏幕名称和媒体路径须与本机一致。

```sh
MANPING_FS_SCREEN="HISENSE-TV" MANPING_FS_MEDIA=/path/to/video.mp4 \
MANPING_FS_CYCLES=5 MANPING_FS_PROBE=/tmp/fs.json \
  ".build/ui/满屏 Debug.app/Contents/MacOS/Manping" --ui-fixture --skip-auth --ui-page popular
```

默认使用主窗口。加 `MANPING_FS_WINDOW=detached` 可测独立播放窗口，再加 `MANPING_FS_COMPACT=1` 可从独立窗口的浮动模式测试播放器全屏入口；`MANPING_FS_FRAME=x,y,w,h` 可设置起始位置和尺寸。每次只运行一个实例。请让测试窗口保持前台，探针会检查窗口中心是否能收到鼠标点击。报告记录每轮的通知耗时、主线程采样间隔、可选的 mpv 绘制计数，以及退出后约 1 秒和 2.5 秒时窗口所在的屏幕和前台状态。指定屏幕不可用、窗口丢失前台或出现至少一秒的采样／绘制空档都会标记失败。`maxObservedDrawGapMs` 包含采样误差，且绘制计数不能证明 AppKit 原生动画中的快照或电视实际呈现连续；仍需在外屏上观察。

2026-11-24 在 HISENSE-TV（4K、60 Hz）开启前台调度复测。原生快照转场中，mpv 持续绘制，ScreenCaptureKit 对测试窗口采样的灰阶标记仍有 0.55–0.71 秒没有变化。播放窗口改为在 Space 切换期间保持实时绘制，到桌面后再还原尺寸和窗口顺序。对普通主窗口、铺满可用区域的主窗口、独立窗口和浮动窗口各切换五轮，退出后窗口均在前台，稳定阶段均采到视频标记。四组退出期间的最长标记更新间隔为 0.58 秒，包含素材自身约 0.14 秒的更新周期。这是 macOS 合成输出的测量。

fixture 使用隔离身份、合成封面与业务响应，不读取保存的凭据、不加载在线媒体、不发送真实账号写操作。Debug 支持 `--ui-page`、`--ui-theme`、`--ui-window-size`、`--ui-video-tab`；截图通过窗口 PID/尺寸和登录面板状态校验。生产外部 mpv IPC 的本地检查命令：

```sh
.build/out/Products/Debug/Manping --ui-fixture \
  --ui-runtime-checks scripts/fixtures/mock_mpv.py
```

## 构建自包含 Release 包

`dist/` 下仅允许写 `dist/release/`，其它目录全部只读。首次打包默认拒绝覆盖已有输出；重打包使用显式的 `--replace-release`：先在 `.build/release-stage/` 构建并验证，再替换 `dist/release/`，旧 Release 保留在 `.build/release-backups/`。

首次从干净源码创建固定 libmpv 时：

```sh
python3 scripts/build_mpv.py
python3 scripts/bundle.py --verify-inputs
python3 scripts/bundle.py --output dist/release/满屏.app
open dist/release/满屏.app
```

若 Homebrew 已更新，但锁定版本仍在 Cellar 中，可在项目内直接使用这些版本，另选一个未占用的输出目录。

```sh
python3 scripts/build_mpv.py --locked-cellar
python3 scripts/bundle.py --locked-cellar --verify-inputs
MANPING_SIGN_IDENTITY=- python3 scripts/bundle.py --locked-cellar --output .build/check-release/满屏.app
python3 scripts/verify_bundle.py --app .build/check-release/满屏.app --static-only
```

`--locked-cellar` 会先核对库及 FFmpeg 的路径、版本和 SHA-256。Meson 在私有临时目录内使用锁定 keg 的 pkg-config 信息。打包时，依赖枚举和实际复制按同一映射解析 Homebrew 的 `opt` 链接，最终校验完整依赖。此模式不更改系统软链接，不能和 `--update-lock` 同用。缺少锁定版本或哈希不符时构建会失败。上例使用临时签名，仅用于本地验证。

应用声明的最低版本为 macOS 27.0。`build_mpv.py` 同时设置 `MACOSX_DEPLOYMENT_TARGET=27.0` 和 Swift 的 `-target arm64-apple-macosx27.0`。旧的 `MpvBuild.json` 缺少 `macOSDeploymentTarget` 时，应当先重建 libmpv。打包脚本校验每个 Mach-O 的目标系统、最低版本和 RPATH，拒绝要求更高系统版本的输入。静态检查不能替代在目标系统上启动应用。

已有 Release 时重新打包与只读校验：

```sh
python3 scripts/bundle.py --replace-release
python3 scripts/verify_bundle.py --static-only
```

`build_mpv.py` 只在项目 `.build/` 内建立 Meson 环境、下载校验固定 mpv 0.41.0 源码、应用锁定补丁并构建 arm64 libmpv，不安装或覆盖 Homebrew。现有 shader 资源已经入库，常规产品构建无需重新生成。构建输入和许可证由 `Dependencies.lock.json`、打包时写入 App 的 `Contents/Resources/MpvBuild.json` 与 `ThirdPartyNotices/` 记录。

若在另一台机器上 Homebrew 依赖的实际 SHA 或绝对源路径与锁文件不同，`--verify-inputs` 会明确失败。核对依赖版本和来源后，可显式运行 `python3 scripts/bundle.py --update-lock --verify-inputs` 记录该机器的输入；不要把校验失败当作成功。

打包脚本在独立 `.build/release-bundle/` scratch 目录运行 `swift build -c release --arch arm64`，避免与 Debug 共用 Xcode 构建数据库；可用 `--scratch-path` 指定另一项目内目录。脚本递归收集 libmpv/FFmpeg 动态库闭包、检查 arm64、重写 install name/RPATH、复制 CA 根证书与许可证，然后按现有方式逐库及 `.app` ad-hoc 签名，最后 `codesign --verify --deep --strict`。包内不依赖 Homebrew 运行路径。HTTPS 保持 ATS/TLS 验证，封面 HTTP 地址统一升级 HTTPS；不放宽 ATS。`dist/release/BundleManifest.json` 记录最终签名后二进制哈希。

## 登录与同一构建的实网验收

登录支持扫码与网页 Cookie，账号凭据加密保存在 `Application Support/Manping/Secrets/`（`LocalSecretVault`，0.1.3 起取代 Keychain，见 [Signing.md](Signing.md)）。调试版使用独立的 `Secrets-debug` 与 `ChatClientConfiguration-debug.json`，不读取正式版凭据，也不迁移钥匙串；`swift test` 等非 App 进程只用内存存储。退出/换号会清理该账号状态并取消在途请求；生成的下载命令不含凭据。账号写操作只在用户主动操作时发送，开发验收仅测试 fixture。

每次 ad-hoc 构建签名变化，防火墙软件可能需要重新放行。不要绕过系统弹窗；等使用者在场时只构建、签名一次，再集中运行只读验收：

```sh
python3 scripts/build_debug_app.py
scripts/live_check.sh --wait 60 --video BV1xx411c7mD --pgc ep837204
```

脚本复用同一个 `.build/ui/满屏 Debug.app`，不重新构建/签名；实网截图包含头像、昵称等个人信息，只允许保存到 `.build/live-private/`，禁止提交。可用 `--pages` 限定待复验页面；专栏用公开 `article:cv<ID>`。截图成功仍须逐页确认数据、空状态与报错，不能代替功能验收。

## AI 与最终验收边界

AI 配置保留原版 22 个 provider 并新增 MiniMax、MiMo、OpenCode Zen、LM Studio 及三个可选套餐。远程模型发现只发 GET，按协议分页，限制 16 MB／1000 模型，容量按自定义／服务器／预置合并；地区与自定义地址变更会清除旧目录。套餐条款、协议路由和核实出处见 [AIProviders.md](AIProviders.md)。API key、附加 secret 只加密保存在本地凭据目录，非秘密配置保存为 `ChatClientConfiguration.json`。设置页和播放/阅读页入口以 Parity 实际状态为准。协议验证只允许 fixture 或本地 mock server，不在开发过程中发起付费调用。

### 用 ChatGPT 套餐（Sign in with ChatGPT）

设置 → AI 服务 → 「ChatGPT 套餐」卡片 → **Continue with ChatGPT**。按 OpenAI 面向开源／本地应用的官方流程（[文档](https://developers.openai.com/siwc/token-sharing-open-source)）：首次登录动态注册本应用（`dynamic_agent_client` → 签发的 `oaiapp_…`），浏览器授权后回到 `http://127.0.0.1:<端口>/auth/callback`，PKCE + RS256 ID token 校验，必须授予 `chatgpt.tokens.use.direct`。令牌只存本地加密凭据库（`Secrets/`，旧 Keychain 条目在首次读取时迁移），刷新令牌轮换且单飞刷新；推理走公开 Responses API（`store:false`、`stream:true`），用量计入 ChatGPT Plus／Pro 套餐，额度用尽时提示「Manage usage」而不会改走其它计费渠道。退出登录会撤销刷新令牌。

### Claude

Anthropic 条款只允许 Claude 订阅（Free／Pro／Max）用于 Claude.ai 与 Claude Code，第三方应用使用订阅 OAuth 令牌属于违规（[说明](https://code.claude.com/docs/en/legal-and-compliance)），因此本应用只支持 Anthropic API key（[console.anthropic.com](https://console.anthropic.com)，按量计费）。预置 Claude Opus 5.5（默认）、Sonnet 5.5、Haiku 5.5、Fable 5.1；这些模型使用 adaptive thinking，总结/评价用 `low`、问答用 `medium` effort，在官方端点上默认开启服务端拒答回退（`fallbacks: "default"`），拒答会给出明确提示。

renderer/shader/mpv 渲染算法和画质保持冻结；允许修复已定位的生命周期资源释放。实际字幕/章节、独立窗口切换、外部工具、系统媒体键、通知授权和磁盘下载仍需在使用者在场时集中复验；物理 HDR/外屏、睡眠恢复和长期运行的未验范围见 KnownIssues。

## 消息「全部已读」的口径与验证

- 回复、@、点赞会请求第一页，并以服务器回读的真实未读数确认结果；私信完整枚举已关注与未关注会话后，只 ACK 到本次首次看到的 `max_seqno`，操作期间新到的消息仍保留未读。
- 角标口径为回复 + @ + 点赞 + `follow_unread` + `unfollow_unread`；`single_unread` 显式使用 `show_dustbin=0`。不包含拦截会话和粉丝团，因而不调用无截止序号的 `batch_update_dustbin_ack`。
- 本地自动验证只用 fake transport / fixture，绝不向真实账号发送 POST。真实账号由用户手动验证：先记录侧栏、消息分类与 Dock 未读数；点击后查看进度与各分类结果，再在手机 B 站核对原消息已读；操作期间用另一账号发送一条新私信，确认它仍显示未读。遇到部分失败可重试，并观察未成功分类保留角标。
- 调试截图使用 `--ui-fixture --ui-page messages`；在启动命令前加 `MANPING_UI_MESSAGE_STATE=running` 或 `MANPING_UI_MESSAGE_STATE=partial` 可展示执行中或部分失败，该环境变量仅在 fixture 模式生效，计数来自进程内样例接口。

## Release 离线性能复验

正常桌面会话中运行以下命令，先完成全部构建，不同时编码素材、编译或运行其它播放器：

```sh
python3 scripts/performance_check.py --generate-media
```

脚本使用包内 FFmpeg 生成 `.build/perf-media/` 下的两份60秒4K60测试片，随后串行测推荐/热门/搜索600项滚动、H.264/HEVC播放、50次真实播放器开关和200次页面切换，最后与本机独立 mpv 对比（未安装时明确跳过）。原始文本和 CPU/RSS CSV 仅保存在 `.build/performance/`，不生成大型 evidence JSON。GPU/能耗不测，不运行 sudo/powermetrics。

可单独运行 `python3 scripts/performance_check.py --only navigation` 检查进入资料页、返回、暂停识别文字和延迟加载。`PAUSE_TRACE` 记录初次加载、重新加载、加载中手动暂停和手动继续时界面实际发布的状态，依次应为 `01`、`01`、`0101`、`1010`。1 表示暂停。额外的状态反转和缺失的阶段都会让检查失败。使用新测试包时添加 `--app <路径>`，保留旧记录时另传 `--output .build/<新目录>`。

`network_stability_check.py` 的 `--audio-media` 可将本地视频和音频分开提供。默认只对视频注入故障，改用 `--fault-track audio --origins single` 可单独测试音频故障。传入 `--refresh same` 检查签发地址不变时的恢复，传入 `--refresh cancel` 检查取消。测试样本生成和判据见[网络测试](Network.md#同址刷新和分轨播放2026-12-27)。

长循环内存复验前应完成 Release 构建及素材生成，运行时暂停其它编译任务。

```sh
python3 scripts/memory_check.py --app .build/check-release/满屏.app \
  --observe-pool-expiry --output .build/memory-300
```

该入口隔离身份，完成 300 次本地播放器创建、渲染和关闭。每 25 次在播放器关闭状态执行 `vmmap --summary`，最终执行 `leaks`。加上 `--observe-pool-expiry` 可在最后一次关闭后继续观察至 95 秒，并在两个闲置时点采集 RSS、`vmmap` 与 `leaks`。小内存设备和显式修改过 `MANPING_MPV_POOL_IDLE_SECONDS` 的环境，实际回收时间可能不同。测试进程使用本地样本且不读取登录凭据。检查数据只保存在 `.build/`，无需提权。

延长观察时，脚本在关闭至少 95 秒、完成最后一次取样后发送 `idle.resume`。应用收到后从原来的弱引用名单重新统计，输出 `phase=post_idle_ack`。缺少这条记录、记录不完整、引擎仍运行、存在旧播放器或视频表面、保留了多个不同的视频层时均会失败。同一个池内层可能对应多次加载记录。未支持该标记的旧包可运行普通采集，无法通过延长观察核验。`leaks-final.txt` 和 `leaks-extended-idle.txt` 仍需分别检查，`leaks` 为 0 时仍可能有不应继续被引用的对象。

需要对比分配时使用 `python3 scripts/memory_check.py --app .build/check-release/满屏.app --iterations 150 --stack-graphs --observe-pool-expiry --output .build/mem-diff`。脚本仅对子进程设置 `MallocStackLogging=1`，在第 25、150 次关闭时保存 `memgraph` 和堆统计。原始堆图只留在本机 `.build/`，不提交。

Release 中的开发诊断入口必须显式启用隔离 fixture：

```sh
dist/release/满屏.app/Contents/MacOS/Manping --perf-fixture --perf-scroll popular
dist/release/满屏.app/Contents/MacOS/Manping --perf-fixture --perf-play-local .build/perf-media/testsrc2-hevc-4k60.mp4
dist/release/满屏.app/Contents/MacOS/Manping --perf-fixture --perf-stability --perf-media .build/perf-media/testsrc2-h264-4k60.mp4
```

上面三项诊断使用独立设置、模拟身份和传输，不访问真实凭据或在线媒体。本地播放使用实际内嵌播放器和 Surface。滚动以 NSView 的 display link 回调间隔计时。播放掉帧仅计算 5 秒预热后的计数差，阈值保持 `<0.1%`。另需确认 VideoToolbox、实际绘制及 `PERF playback EXPOSURE continuous=1`。即使终点已恢复可见，测量期间曾完全不可见也不能通过连续可见性检查。进程正常退出只表示完成采集，检查 `PERF playback END` 的 `result` 才能得出播放结论。

以 `PERF playback COUNTERS` 核对预热和结束时直接从播放器命令队列读取的累计值。`vo_end - vo_start` 和 `decoder_end - decoder_start` 必须分别等于 `END` 中的两项增量。首个 `SAMPLE` 标为 `counter_source=warm`，其余标为 `counter_source=cached`。后者为周期读数，不能取代结束值。出现无效时间窗、读数不可用、计数回退或两次读取跨越媒体世代时，检查会失败。

验证后台行为时，另跑一次 `--perf-play-local`，在预热后盖住整个测试窗口，再移开遮挡。用 `PERF playback SAMPLE` 的 `media_s`、`expected` 和 `offscreenActive` 确认媒体推进和窗口状态。对照 `offscreenTimer` 与帧数，普通模式稳定后应按通知推进，平滑模式或尚未排空的同步帧可以继续按刷新节拍推进。保留非连续可见的失败记录。

库内确认跳过的运动帧只计入 `offscreenSkips`。实际离屏绘制只计入 `offscreenFrames`。稳定停止后两项分别与 `offscreenSkipSwaps`、`offscreenSwaps` 相等，播放途中这两对的未回报数量合计最多为 1。`offscreenFailures` 应为 0。没有 `manping_mpv_consume_hidden_v1` 的旧库继续执行真实离屏绘制，跳过数应为 0。两类后台处理都不算屏幕绘制。

解除遮挡后检查实际绘制的第一帧、暂停截图和弹幕。要发现旧插值缓存残留，可以用两段颜色不同的合成视频，在第一段隐藏，第二段恢复，并让视频图层与小型离屏目标同为 160 × 90 像素。单独记录恢复后的首次 GL 绘制和后续窗口图，避免稍晚截图错过异常首帧。直接用 `swift test --filter PlaybackResumeTests` 可以覆盖回调过期、加载时暂停、关闭和复用。计数规则及实播对照见[后台恢复](Performance.md#普通模式和刷新时钟切换)。

测量播放时间时，把抓堆快照的轮次与普通实播分开。`leaks --outputGraph` 采集运行中进程会显著延长播放耗时，连续抓取可能耗尽原有超时余量。起停测试可用 `scripts/memory_check.py --stack-graphs` 在播放器关闭的检查点采集。处理已有快照时把文件名传给 `heap -s`。详细对照见 [连续播放的分配快照](Performance.md#连续播放的分配快照)。

### 隐藏恢复第一帧和暂停跳转

在 Apple Silicon Mac 上，用当前源码、Xcode 和可信的本地应用包运行。命令从项目根目录执行，结果目录必须是 `.build` 下的新目录，且不能写在应用包里。复测时更换目录名。

```sh
python3 -B scripts/verify_hidden_frames.py \
  --app "dist/release/满屏.app" \
  --output .build/hidden-frames-1
```

工具在临时目录生成两段 Y4M 色块，用应用包自己的 libmpv、当前 C 桥和独立 CGL 上下文进行八次离线检查。无需网络、登录、系统录屏或外置播放器。三次播放中，在第 30 次绘制后，160 × 90 的目标仍是蓝色。接着消费 120 次更新，期间不绘制。恢复绘制的第一帧及之后三帧都应为绿色。另两次先暂停，再精确跳转并故意停顿约 600 ms。确认帧交接过期后，使用正常更新完成绘制、交换和当前帧读取。注入的停顿不计作跳转延迟。

最后三次验证关闭与复用。分别保留未消费帧和未回报的交换，在关闭时取消交接。每次测试使用同一个引擎连续重开四次，检查迟到的旧回调、首次绘制的颜色、最后一次暂停起播，以及停止和新帧的等待时间。关闭后再归还已有的交换，不能凭空补报。

检查退出码、`summary.log` 和 `results.json`。JSON 包含库的 SHA-256、颜色、交换次数、关闭与重开耗时及读取结果。旧库缺少所需扩展时，专项检查会失败。应用兼容回退和真实窗口上屏需要分别验证。

## Linux／云环境的核心回归与基准

Linux 无法构建 AppKit／Metal 播放器，但可使用 Swift 6.2.4 与 Python 3 测试 AI 流式解析、字幕清理、时间码的生产源码：

```sh
python3 scripts/portable_core_check.py
python3 scripts/portable_core_check.py --benchmark --baseline-ref 57d408f --repeats 15
```

脚本在 `.build/portable-core/` 创建无第三方依赖的 SwiftPM 包，直接复制指定生产文件，并以 Release 编译。两组代码全部编译后才串行计时，每个场景预热一次；结果含原始样本、输出数量、编译器版本、Git 状态与源文件 SHA-256，保存在 `.build/portable-core/results.json`。基线提交只做文件拆分、未改变算法，复现对比时需保留其 Git 历史。只跑当前版本的耗时可省略 `--baseline-ref`。

独立包定义的 `MANPING_PORTABLE_CORE` 只关闭 Apple 本地模型的系统状态查询；常规 App 构建不定义它。Linux CI 自动执行这些测试，不以共享 runner 的计时作为硬门槛。测试文件同时属于完整 `ManpingCoreTests`，可随 Mac 的 `swift test` 运行。云端通过不代表完整 macOS App、UI、播放、HDR 或能耗通过，实测结果和限制见 [Performance](Performance.md)。

## 来源与许可

[第三方许可说明](../ThirdPartyNotices/README.md) 和 `Dependencies.lock.json` 记录依赖来源。项目基于 GPL-3.0 上游，shader 和 SDK 保留各自许可。ad-hoc 签名用于个人本机运行，不等同 Developer ID 或公证；对外分发时必须一并提供本项目、对应依赖源码、构建说明和实际许可证。
