# M9 性能验收

0.1.6 的发布构建和离线范围见[版本验收](Parity.md#016-发布检查)。下列[起播与关闭](#2026-12-28-起播与关闭复验)、[暂停截图](#暂停跳转和逐帧截图)、[后台开销](#后台开销与自动连播)、[连续关闭](#连续关闭和闲置回收)和[倍速](#普通模式的倍速和高帧率)结果来自发布前的本地构建。各节保留了原始失败、复测、机型和测量范围。最新限制见[已知问题](KnownIssues.md)。

<details>
<summary>历次复测索引</summary>

- [界面、缓存与下载](#2026-12-26-界面缓存与播放复测)、[播放器内存](#libmpv-同步对象和悬停回调)、[截图与播放连续性](#2026-12-27-截图与播放连续性)和[首次整包复测](#2026-12-27-本地测试包)。
- [最低系统版本和加载状态](#2026-12-27-兼容性与播放时序复测)、[同址刷新和分轨故障](Network.md#时间轴修复后的网络复测)及[时间轴和长时间运行](#2026-12-27-时间轴修复与交付包)。
- [可见窗口的帧通知](#2026-12-27-普通帧唤醒与弹幕遮挡处理)、[平滑播放的隐藏窗口](#2026-12-27-平滑播放隐藏时的测试构建)、[普通播放与片尾](#2026-12-27-普通播放与后台恢复)。
- [后台开销与首帧](#2026-12-27-后台开销与首帧修复)、[首次截图反例](#暂停后立即截图的两个反例)、[换源首次显示](#换源后的首次绘制)、[暂停截图和换源修复](#2026-12-27-暂停截图和换源重绘)及[后续跳转反例](#暂停状态下跳转和换源)。
- [暂停跳转和连续截图](#2026-12-27-暂停跳转和连续截图)、[下载清理版复验](#2026-12-28-下载清理版复验)和[计数滞后的原因](#两倍速失速和计数滞后)。

</details>

2026-10-14，M1 Max（10 CPU／32 GPU／64GiB），macOS 27.0.1，Release／arm64。窗口1280×850pt、backing scale 2，显示器120Hz；滚动 displayLink 请求60Hz。测试串行运行，无同时编译或编码。M9 原验收包主程序与滚动候选的 SHA-256 均为 `fe11778cf0f4c055e3a2e8121512fc9e94f2562aab9b1d0f847cc48c155ff2d7`。

## 列表

真实推荐、热门、搜索网格，各600个唯一 fixture 条目，共用8张512×288合成封面缓存位图；不覆盖500张独立图片的冷解码或实网翻页。预热2秒后以2400pt/s往返滚动30秒；实际位移约0–59720pt，几何更新至少1798次且均确认往返。统计的是 [NSView displayLink](https://developer.apple.com/documentation/appkit/nsview/displaylink(target:selector:)) 回调实际到达间隔，不等同 GPU 完成或物理呈现时间。

| 页面 | p50 ms | p95 ms | p99 ms | >25ms占比 | CPU均／峰 % | 判断 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| 推荐 | 16.667 | 16.704 | 18.545 | 0.0000 | 25.51／86.60 | 本轮60Hz节奏通过 |
| 热门 | 16.667 | 16.702 | 20.651 | 0.0556（1/1800） | 25.85／87.30 | 接近60Hz，仍有1次慢回调；保留未严格稳定的结果 |
| 搜索 | 16.666 | 16.702 | 18.235 | 0.0000 | 26.02／85.50 | 本轮60Hz节奏通过 |

首轮 >25ms 占比分别为1.1204%／0.6138%／1.9729%。独立 `sample` 诊断轮显示主线程开销集中在 SwiftUI 布局、AttributeGraph 更新，并包含合成封面的布局。修正了测试额外开销：合成封面一次栅格化并复用，贴近生产缓存位图路径；直接驱动 NSClipView，避免每帧写 ScrollPosition 带来的额外视图事务。保留真实卡片、LazyVGrid、数量、速度及阈值；renderer未改。诊断采样轮不计入上表，修正后仍存在的热门慢回调不剔除。

2026-10-17 视觉统一后，在同一台机器上同日对照（120Hz 屏、60Hz 节奏）：
- 改造前 HEAD：p95 为 21.1／23.1／23.0 ms，>25ms 占比 0.11／0.06／1.18%。
- 改造后：p95 为 21.2／23.9／21.1 ms，>25ms 占比 0.11／1.17／0.11%。

两者在噪声范围内持平。当天的基线比上表更高，属于环境差异，不表示改造带来回退。改造过程中发现两点：
- 给整块内容面板加 `.shadow` 会让超时帧升到约 7–8%。阴影已改为挂在静态背景上。
- 卡片的悬停阴影也改为只在悬停时挂载。

## 4K60 播放

使用包内 FFmpeg 9.0.2 生成两份60秒 `testsrc2 3840×2160@60 + sine 48kHz/AAC`，H.264 High 35Mbps／HEVC Main 25Mbps，均为8-bit YUV420。素材仅 `.build/perf-media/`。实际内嵌 Surface 播放，音量0保留音频解码和时钟，弹幕关闭，默认 high-quality／VideoToolbox。预热5秒后取计数差，分母为 CFR60 × 实际媒体推进；确认渲染帧推进。

| 播放器／素材 | 观测帧数约 | VO掉帧 | decoder掉帧 | 合计掉帧率 | hwdec-current／estimated-vf-fps | CPU均／峰 % | <0.1% |
| --- | ---: | ---: | ---: | ---: | --- | ---: | --- |
| App H.264 | 3297.0 | 0 | 0 | 0.000000% | videotoolbox／60.000 | 21.14／42.00 | ✅ |
| App HEVC | 3295.0 | 0 | 0 | 0.000000% | videotoolbox／60.000 | 21.89／85.20 | ✅ |
| 独立 mpv H.264 | 3286.1 | 0 | 0 | 0.000000% | videotoolbox／60.0 | 24.00／35.80 | ✅ |
| 独立 mpv HEVC | 3287.1 | 0 | 0 | 0.000000% | videotoolbox／60.0 | 24.86／37.00 | ✅ |

独立 mpv 0.41.0 使用相同素材、profile、硬解、音量、音频同步及缓存设置，窗口请求847×651pt。App为libmpv/OpenGL（FBO1694×1302），独立版为gpu-next/macvk（IPC报告OSD848×652）；输出后端和尺寸口径不同，不作为等像素GPU或能效比较。两者均是4K源解码，未证明原生4K输出渲染。掉帧属性按 [mpv 0.41.0 固定文档](https://raw.githubusercontent.com/mpv-player/mpv/v0.41.0/DOCS/man/input.rst) 解释；估算fps不是分母。首次独立HEVC试跑与编译重叠，已排除，使用上述无并行编译的结果。


最终补缺Release（SHA前缀 `8d1f23a532e242aa`，同上面的300次修后候选）在全部构建完成后串行复测同一素材：

| 素材 | 预热后约帧数 | VO／decoder增量 | 掉帧率 | hwdec／估算fps | CPU均／峰 % |
| --- | ---: | --- | ---: | --- | ---: |
| H.264 | 3294 | 0／0 | 0.000000% | videotoolbox／60.000 | 25.46／44.90 |
| HEVC | 3296 | 0／0 | 0.000000% | videotoolbox／60.000 | 26.54／77.60 |

两者仍通过 `<0.1%` 目标；HEVC预热内VO计数为1，保留该观测，按既定规则只以5秒预热后的增量计算。文本/CSV在 `.build/performance-final-gaps/`；这次重测验证生命周期锁修点后播放无该指标回归，不重新声明滚动或物理显示验收。

## 生命周期与内存

M9 原验收 Release 完成50次实际播放器创建／渲染／关闭和200次页面切换，约107秒。每10次采样RSS；下表节选，完整逐10次文本留在 `.build/performance-refined/stability.log`。

| 播放起停次数 | 0（冷启动） | 10 | 20 | 30 | 40 | 50 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| RSS MiB | 99.250 | 288.531 | 295.094 | 302.016 | 323.922 | 327.344 |

| 切页次数 | 0 | 10 | 100 | 110 | 200 | 再闲置2秒 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| RSS MiB | 327.344 | 336.312 | 336.062 | 324.031 | 324.219 | 324.219 |

起停阶段RSS持续上升（第10→50次+38.813MiB），切页阶段稳定并回落。每10次及最终检查，旧Player／Surface／VideoLayer弱引用保留数均为0，当前引擎关闭；按设计排除最后一个仍被AppModel持有的已关闭Player。未发现这些Swift对象滞留，但不能据此排除底层分配问题。该轮driver／allocator缓存解释仅为推断；后续300次定位出浏览页自身引用环，见下一节。保留原始结果，不强制清理allocator或修改渲染算法。


## 300 次起停定位与修复

2026-10-14，沿用上面的机器、窗口、600项fixture和本地H.264 4K60素材。两轮均为Release，串行创建、确认媒体/渲染帧推进、关闭300个真实libmpv引擎；每25次在播放器关闭状态停5秒执行 `vmmap --summary`，最后闲置并执行 `leaks`，不提权。原始文本仅 `.build/memory-300/` 与 `.build/memory-300-fixed-stop/`，复现入口 `python3 scripts/memory_check.py`。采样工具和测试本身有开销；这是关闭状态的累计分配诊断，不代替连续播放能耗测量。

| 次数 | 修前 footprint MiB | 修前 DefaultMalloc 活跃 MiB | 修前 IOSurface 驻留 MiB | 修前 IOAccelerator graphics 驻留 MiB |
| --- | ---: | ---: | ---: | ---: |
| 25 | 242.4 | 40.5 | 5.531 | 25.4 |
| 50 | 205.2 | 50.5 | 5.531 | 15.1 |
| 100 | 204.5 | 70.5 | 5.531 | 23.5 |
| 150 | 227.6 | 90.2 | 5.531 | 26.6 |
| 200 | 240.3 | 110.3 | 5.531 | 18.5 |
| 250 | 258.0 | 130.3 | 5.531 | 20.4 |
| 300 | 277.2 | 150.4 | 5.531 | 20.4 |

修前 `leaks` 报15658个分配、41657024 bytes（39.727MiB），其中300个 `BrowseFeedModel` 根引用环：feed → loader closure → SwiftUI View/StateObject → feed。每次退出播放重新装载推荐页，600项列表被保留，DefaultMalloc活跃字节25→300近线性增加109.9MiB，尚未进入平台期。播放器、主Surface/VideoLayer弱引用为0并不能排除这个页面模型泄漏。修复为loader显式捕获参数/service，页面离开时取消并清空loader；重新进入仍可恢复分页和刷新。

另发现mpv 0.41原生剪贴板后端299个16-byte `Clipboard` 根泄漏（共4784 bytes）：该后端没有uninit。App剪贴板由NSPasteboard负责，默认mpv按键已禁用，因此初始化前清空 `clipboard-backends`，旧自定义lib不支持时忽略该可选设置。未改变渲染算法、画质、CGL/FBO分配或锁定mpv补丁。

修复后的第一次对照在25–50次区间停止推进，线程 `sample` 确证关闭主线程持gate等待CGL、CA渲染线程持CGL等待gate。该中断轮保存在 `.build/memory-300-fixed/`，不计作完成或平台期。统一timer/canDraw/draw/stop为CGL→gate，进入CA display前释放双锁；迟到回调看到engine=nil，资源释放顺序仍为render context→mpv handle，未改渲染算法。修点独立复核、build及285tests/2skip/0fail通过后重新运行完整300轮。

修前IOSurface驻留保持5.531MiB；IOAccelerator graphics未随循环线性增长，最终闲置后降至7.438MiB。增长主因有自身引用环证据，不能继续笼统归为GPU驱动缓存。



修后完整300轮耗时533.5秒、13次vmmap采样，主程序SHA-256 `8d1f23a532e242aa0c2971c7b71296ea8999399c58bd911fc3ec9a07313f58d7` 与本轮最终Release一致。无卡死；关闭状态旧Player/Surface/主VideoLayer弱引用均为0，当前可见BrowseFeedModel恒为1。

| 次数 | 修后 RSS MiB | 修后 footprint MiB | 修后 DefaultMalloc 活跃 MiB | 修后 IOSurface 驻留 MiB | 修后 IOAccelerator graphics 驻留 MiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| 25 | 296.500 | 219.4 | 36.9 | 5.531 | 15.0 |
| 50 | 310.453 | 234.9 | 43.2 | 5.531 | 17.5 |
| 100 | 326.609 | 248.5 | 56.1 | 5.531 | 16.1 |
| 150 | 346.516 | 233.9 | 68.4 | 5.531 | 24.1 |
| 200 | 358.594 | 202.7 | 81.0 | 5.531 | 16.4 |
| 250 | 371.359 | 218.0 | 93.7 | 5.531 | 30.8 |
| 300 | 389.516 | 219.0 | 106.2 | 5.531 | 28.2 |
| 闲置 | 389.203 | 198.1 | 106.1 | 5.531 | 7.563 |

修后 `leaks` 未再报告BrowseFeedModel/Clipboard根；仍报416个节点、19936 bytes（19.5KiB），三个根关联AppIntents `LNProcessInstanceRegistryClient` 的NSXPCConnection，不能归为防火墙软件。工具提示restricted-process，结果不证明所有底层泄漏均已排除。

最终 `heap -s` 仅1个BrowseFeedModel、1个当前已关闭PlayerModel，没有列出VideoLayer、VideoSurface、互动或评论模型实例；存在1374个AGX render pipeline、1367个GLR pipeline等驱动对象。但只有最终分类快照，另有59919319 bytes未分类non-object且无分配栈，**不能确认全部剩余增长是驱动缓存**。

结论：已确证的自身引用环和mpv剪贴板微漏已修，关闭锁反转已修并完成300轮；footprint及IOSurface驻留在这轮有界，RSS25→300仍+93.016MiB、DefaultMalloc活跃仍+69.3MiB，未进入平台期。**内存无持续增长目标仍未通过，剩余归因未完成**。本次定位从UTC18:03:34至18:52，约49分钟，在60分钟上限内结束；不根据猜测修改CGL或渲染算法。后续需分配调用栈或更长期同类别快照，不以footprint稳定替代RSS/活跃分配结论。


CPU由 `ps` 每0.5秒采样，100%表示一个逻辑CPU；App表格均值包含启动，独立mpv均值只含预热后，不能直接据此比较效率。生命周期CPU均30.04%、峰82.80%，RSS峰337.27MiB。GPU／能耗：**未测**，未运行 sudo／powermetrics。HDR、外屏、睡眠及整夜运行未测。

结论：本轮两种4K60实解码达到掉帧目标，推荐／搜索滚动通过本轮60Hz节奏；热门的单次慢回调和播放器循环RSS/活跃分配残余增长仍保留未达项；300次已定位并修复自身browse引用环、Clipboard微漏及关闭死锁。有限测试不代替物理显示和长期验收，见 [KnownIssues.md](KnownIssues.md)。复现：`python3 scripts/performance_check.py --generate-media`；原始文本／CSV仅在 `.build/`，没有新增性能 evidence JSON。

## 45分钟确定性分配差分（2026-10-14）

同一Release、H.264本地素材与1280×850窗口，以 `MallocStackLogging=1` 完成150次实际起停；25/150次关闭后等待采集器ACK，用 `leaks --readonlyContent --outputGraph=...` 保存 `.build/mem-diff/c25.memgraph`、`c150.memgraph`。两图可被heap/malloc_history读取，未修改签名或entitlement。该系统的stack logging默认lite，不能加fullStackHistory；实际分配转到MallocStackLoggingLiteZone，不能把DefaultMallocZone的变化当作产品改善。

`heap -s --diffFrom=c25.memgraph c150.memgraph` 显示新增且仍存活的分配；下表为两个完整 `heap -s` 的**净字节差**，同名类型的多行先求和，校验分类总字节分别等于原始header的45171644和79913020。净增34741376 bytes（33.131958MiB），第25→150次平均0.265056MiB/次。每类读取最大新增地址的完整创建栈，前两类另对全部1172个新增地址合并栈。

| 排名 | 增长类型（缩写） | 净增bytes | 净增MiB | 栈中的创建路径 |
| --- | --- | ---: | ---: | --- |
| 1 | malloc/dispatch_data_create | 9030400 | 8.612061 | Metal newFunctionWithGLIR ← GLDPipelineProgramRec.update |
| 2 | malloc/std::basic_string::__assign_external | 5900288 | 5.626953 | AGX Fragment/Vertex ProgramVariant 构造 |
| 3 | AGX::G13::VertexProgramVariant | 3000320 | 2.861328 | AGX创建vertex variant ← GLDDeviceRec pipeline lookup |
| 4 | AGX::G13::FragmentProgramVariant | 2400256 | 2.289062 | AGX创建fragment variant ← GLDDeviceRec pipeline lookup |
| 5 | malloc/AGX FragmentProgramVariantESLState | 2100224 | 2.002930 | AGX fragment variant ESL state构造 |
| 6 | AGXG13XFamilyRenderPipeline | 1800192 | 1.716797 | AGX newRenderPipelineState ← GLDDeviceRec |
| 7 | AGXG13XFamilyFragmentProgram | 1200128 | 1.144531 | AGX fragment program构造 |
| 8 | AGXG13XFamilyVertexProgram | 900096 | 0.858398 | AGX vertex program构造 |
| 9 | GLRRenderPipelineState | 900096 | 0.858398 | GLDDeviceRec.getRenderPipelineStateFromKey |
| 10 | malloc/MTLCompilerFSCache::getElementImpl | 758080 | 0.722961 | Metal MultiLevelCacheBase.getElement／compiler cache |

前十项合计27990080 bytes，占净增长80.57%。dispatch-data全部新增9030400 bytes均含newFunctionWithGLIR创建栈；C++ string全部新增5900288 bytes由AGX ProgramVariant构造（fragment5000192、vertex900096）。GLR和AGX render pipeline数量分别112→698、119→705，各+586；代表栈上游为App draw→libmpv→glDraw→AppleMetalOpenGLRenderer/AGX。这属于播放器触发的系统图形pipeline分配，不是本应用的日志/历史数组证据。

最大新增dispatch-data的反向持有链为MTLLibraryDataWithGLIR→_MTLFunctionInternal→GLRRenderPipelineKey.copy→CFDictionary键存储→GLDDeviceRec；支持图形驱动pipeline-key缓存字典持有这笔可达分配。该链是代表分配的证据，不证明每笔分配都是正常缓存或有上界。剩余19.43%含AppKit/SwiftUI等类型，未逐笔完成归因；不宣称所有底层泄漏均被排除。

heap中归属Manping二进制的具名类净增只有125个WeakPlaybackRecord、6000 bytes，是本次诊断有界弱引用记录；未见具名播放器/浏览/互动模型随起停增多。该分类不覆盖libswift泛型存储或剩余未逐笔归因分配，不能据此排除全部应用相关内存。

结论：主要增长已定位到系统OpenGL→Metal pipeline及缓存路径，未找到需要新增修复的应用容器/observer证据。按用户要求不硬改系统缓存，不改变renderer、shader、mpv配置或签名；本轮仅增强确定性诊断。无产品层修复，因此后续150次是同配置重复对照，不称“修后下降”。

同一Release再次完成150次同配置对照（两轮均MallocStackLogging=1、同素材与关闭态graph采样；没有产品改动）：

| 轮次 | 第25次全堆活跃bytes | 第150次全堆活跃bytes | 净增MiB | MiB/起停 | 是否下降 |
| --- | ---: | ---: | ---: | ---: | --- |
| 首轮 | 45171644 | 79913020 | 33.131958 | 0.265056 | 基准 |
| 重复对照 | 45515148 | 80827400 | 33.676388 | 0.269411 | 无明显下降 |

两轮分别255.8/259.6秒，150个实际引擎、7次关闭态vmmap及ACK全部完成，无卡死；旧播放对象为0、可见browse为1。Pipeline数首轮+586、对照+592，符合仍累积的观测，不证明正常缓存或平台期。**内存无持续增长目标仍未通过**。renderer/设置保持原样；系统缓存根因不做无依据的“清缓存”补丁。

原始graph/栈/类别净差TSV仅留 `.build/mem-diff/`，不提交。复现：`python3 scripts/memory_check.py --iterations 150 --stack-graphs --output .build/mem-diff`；heap class-pattern不外加^/$，例如 `heap -s --diffFrom=c25.memgraph --noContent --addresses='malloc in dispatch_data_create' c150.memgraph`，再用 `malloc_history c150.memgraph -fullStacks <address>`。本轮没有新增evidence JSON。

本轮 `swift build` / `swift test` 通过（285项、2跳过、0失败）；安全重打 `dist/release` 后46签名后哈希、arm64、依赖闭包、无Homebrew RPATH和strict codesign全部通过。最终主程序SHA-256 `7d4b0ba5368e8fdc4a93c537ba05616bb4b7ecbfdd2fccd50e251705b4b7c3d5` 与两次150测量包相同。本轮约27分钟完成，未超45分钟上限；未新增产品内存修补。


## 引擎复用（2026-10-17，f1085f3）

根因是每次播放都新建 VideoLayer（CGL context + mpv render context），GL program 每次重编译进系统 GLDDeviceRec pipeline 缓存。`MpvEnginePool` 保留一个已关闭的引擎和它的 render layer（`stop` 后重置 pause/speed），下一个播放器在库路径与画质 profile 相同时直接复用，90 秒未复用则释放。只改生命周期，渲染算法不变。

| Release，150 次起停 | 第 25 次 | 第 150 次 | 25→150 |
| --- | ---: | ---: | ---: |
| RSS MiB（复用前） | 296.5 | 346.5 | +50.0 |
| RSS MiB（复用后） | 305.3 | 323.2 | +17.9（100→150 仅 +2.9） |
| DefaultMalloc 已分配 MiB（复用后） | 60.3 | 64.8 | +4.5（复用前活跃 +31.5） |
| footprint MiB（复用后） | 450.2 | 423.5 | 无增长 |

149 次复用，每次都确认播放推进并渲染出帧。代价：停放期间保留视频尺寸的渲染缓冲，footprint 比不复用时高约 230MiB；`MANPING_MPV_POOL_IDLE_SECONDS=2` 的 50 次对照中，闲置后引擎被释放，footprint 回到 220.5MiB。复现：`python3 scripts/memory_check.py --app <Release app> --iterations 150 --output .build/memory-pool`。

## 弹幕运动流畅度（2026-10-18）

测量方法：调试报告里的 `dmMotion` 记录每一帧「媒体时钟前进 ÷ 两帧上屏时刻之差」，匀速时应恰为 1；同时统计帧率、帧间隔抖动、零前进帧和倒退次数。`dmRender` 记录渲染线程的单帧 CPU 耗时。测试屏幕为内建 Liquid Retina XDR（ProMotion，最高 120Hz），未登录实网播放。

| 场景 | 弹幕帧率 | 速度偏差 RMS | P95 | 零前进帧 / 秒 | 倒退 / 秒 | 最长帧间隔 |
| --- | --- | --- | --- | --- | --- | --- |
| 改前 · 番剧（约 24fps） | 46 | 24% | 32% | 6.4 | 0.17 | 93 ms |
| 改前 · 老 UGC（约 13fps） | 54 | 40% | 76% | 7.5 | 1.5 | 95 ms |
| 改后 · 番剧 | 120 | 0.8% | 0.8% | 0 | 0 | 8.4 ms |
| 改后 · 老 UGC（15fps，含一次 seek） | 119.3 | 1.2% | 1.3% | 0 | 0 | 16.7 ms |
| 改后 · 4K120 源（480P） | 120 | 0.1% | 0.2% | 0 | 0 | 8.3 ms |

根因与对策：
1. 位置用 mpv `time-pos`（按视频帧 PTS 量化）每 100 ms 硬写一次，取样时间戳又取自主线程收到消息的时刻 → 每次校正都是一次跳变，低帧率时会倒退。改为在轮询线程按同一时刻取 `audio-pts`（逐采样）喂给锁相环时钟：位置是一条直线，样本只微调斜率（±4%，约 1.5 s 收敛）；seek 显式重置并忽略迟到的旧样本；缓冲 / 卡顿时原地等待，不回跳。
2. MTKView 在主线程绘制，被 SwiftUI 抢占，只有 43–54 fps、偶发 70–135 ms 停顿。改为 CAMetalDisplayLink 驱动的独立渲染线程，按每帧上屏时刻取位置；帧率跟随显示器（最高刷新率，省电时 ≤60），暂停 / 关闭时 10 Hz 空转。
3. 每帧重算字形计划并为每个字形分配临时数组：2.37 ms/帧。改为只在弹幕集合变化时重新规划，每行布局缓存，顶点直接写入 GPU 缓冲：0.6 ms/帧（纯平移帧 0.44 ms）。
4. 新字形在帧内同步光栅化（含描边、阴影），出现时和 seek 后有 46–92 ms 尖峰。改为后台字形工坊提前 4 s 预渲染，新图集页不清零，旧页字形用 GPU blit 复制；还没就绪的弹幕晚几帧出现，渲染线程不等待：峰值 ≤5 ms，seek 时只丢 1 帧。
5. 滚动方向不再取整像素（原先每帧步长在 4 / 5 px 间交替）。

整体 CPU（含视频解码）从约 45% 降到约 28%，暂停时约 3%。直播开流头 2 秒时间戳不稳定时仍可能有短暂停顿，稳态与点播一致。

## 任务 B：离线稳定性实测（2026-10-18）

环境：MacBookPro18,2 / M1 Max，10 CPU、64 GiB，macOS 27.0.1 (26A434)，Swift 6.4，arm64 Release，接通电源。源码 `a09c87c`，独立测试包 `.build/task-b/app/满屏.app`，主程序 SHA-256 `36e2f72e8d8401c0eb024645424071ea1b64cc343a07a63fa1527a20c9dd53dd`。使用 `MANPING_SIGN_IDENTITY=-` ad-hoc 签名，不查询钥匙串。原有 `dist/release/满屏.app` 未覆盖、未终止。诊断一律 fixture、隔离 UserDefaults、accessory、窗口不激活且鼠标点击穿透；未使用 `live_check.py`、`osascript`、sudo 或系统网络设置。

实际窗口 1638×850 pt、scale 2、120 Hz，App FBO 2460×1384；旧基线窗口 1280×850，输出尺寸不同。测试串行，编译与素材编码结束后才测量。CPU 的 100% 表示一个逻辑核；App CPU 均值包含启动，独立 mpv 只统计预热后，不能直接作为两种后端效率排名。

复现命令（`MODE` 分别取 `playback`、`stability`、`standalone`、`power`）：

```sh
MANPING_SIGN_IDENTITY=- python3 scripts/bundle.py --output .build/task-b/app/满屏.app
python3 scripts/performance_check.py --app .build/task-b/app/满屏.app \
  --only "$MODE" --media-dir .build/perf-media --generate-media \
  --output .build/task-b/local --power-label task-b --power-rounds 2
python3 scripts/memory_check.py --app .build/task-b/app/满屏.app \
  --iterations 75 --output .build/task-b/local/memory
```

构建命令只用于新的输出目录，不能覆盖已存在的测试包。完整命令与每项退出码见 `.build/task-b/local/runs.json`。沿用已有 60 秒 4K60 H.264/HEVC 素材；power 新生成 65 秒 1080p30 H.264/AAC，实测总码率 8,158,613 bps。

验收标准：4K60 预热 5 秒后 VO+decoder 丢帧率 `<0.1%`、VideoToolbox、实际渲染推进；生命周期完整完成且最终旧 Player/Surface 为 0。内存比较第 25→75 轮的增长与旧复用后 150 轮基线（RSS +17.9 MiB、活跃分配 +4.5 MiB），仅判断这轮幅度，不宣称长期平台期或零泄漏。power 没有旧同方法数值基线，只验收完整采集、硬解与掉帧，CPU/POWER 是观测量。

| 场景 | VO / decoder 丢帧 | 丢帧率 | CPU 均 / 峰 % | 结果 |
| --- | ---: | ---: | ---: | --- |
| App H.264 4K60，约3295帧 | 0 / 0 | 0% | 19.15 / 89.0 | 通过 |
| App HEVC 4K60，约3299帧 | 0 / 0 | 0% | 19.61 / 108.2 | 通过 |
| 独立 mpv H.264，约3285帧 | 1 / 0 | 0.030440% | 16.64 / 24.1 | 通过，保留1帧丢帧 |
| 独立 mpv HEVC，约3283帧 | 35 / 0 | 1.066098% | 15.50 / 25.6 | 未通过 |

App RSS 峰值分别 290.95 / 324.89 MiB。App CPU 均值低于旧基线 21.14/21.89% 及最终补缺轮 25.46/26.54%，但不是同日同尺寸 A/B，不计算优化百分比。独立 mpv 仍是 0.41.0、gpu-next/macvk、OSD 848×652，35 帧丢帧集中在媒体 30–37 秒，decoder 计数为 0；目前只能定位到输出端丢帧，不能从该轮断言 App 解码退化或给出更深根因。未修改外部 mpv 或渲染算法。

50 次实际播放会话起停、200 次切页在 85.6 秒完成，无卡死；第10/50轮 RSS 324.31 / 338.58 MiB，切页闲置后 326.95 MiB。CPU均/峰58.96/100.9%，高于旧轮30.04/82.8%，属于待归因信号：窗口、UI版本、复用和单位时间内起停速度均有差异，不能据此断言单一模块回归，也不能把CPU对照称为通过。最终旧 Player/Surface 为0，49次引擎复用。日志 `actual_engines=50` 是旧字段，实际代表会话数，不能解释成新建50个引擎；`retained_video_layers=50` 按弱引用记录逐条计数，同一复用 layer 被重复计数，不是50个独立对象。

| 75轮内存诊断 | 第25轮 | 第50轮 | 第75轮 | 最终闲置 |
| --- | ---: | ---: | ---: | ---: |
| RSS MiB | 331.984 | 332.047 | 340.578 | 339.109 |
| footprint MiB（工具标为M） | 502.5 | 501.8 | 504.2 | 473.5 |
| DefaultMalloc 活跃 MiB（工具标为M） | 68.6 | 69.2 | 69.9 | 67.6 |

75轮耗时89.8秒，74次复用，4个checkpoint加最终闲置共5次vmmap全部成功，旧Player/Surface最终为0、可见BrowseFeedModel为1。RSS25→75 +8.594MiB、活跃分配+1.3MiB，低于上述旧150轮增长幅度，但轮数和输出尺寸不同，不证明长期无增长。footprint绝对值比旧450MiB附近高，本轮更大的FBO与图形缓冲是差异因素，未做等尺寸归因，不能称该差值已解决。

`leaks` 成功执行并以退出码1报告 **420个分配 / 20,304 bytes（19.8KiB）**；这是“采集成功且发现泄漏”，不是零泄漏通过。3条NSXPCConnection循环包含AppIntents `LNProcessInstanceRegistryClient makeXPCConnection`，另有5个未分类80-byte根；没有BrowseFeedModel/Clipboard根。与旧416个/19,936bytes接近，仍保留未归因部分，未擅自修改AppIntents或系统图形缓存。原始脱敏文本在 `.build/task-b/local/memory/`。

| power：65秒1080p30，取5秒预热后约60秒，2轮均值 | 空弹幕层开启 | bursty（69条时间线） |
| --- | ---: | ---: |
| App CPU %（CPU-time / wall） | 11.47 | 16.89 |
| top POWER 均值（代理指标，非瓦数） | 11.29 | 16.68 |
| WindowServer CPU % | 30.05 | 46.14 |
| WindowServer 相对前10秒空闲差值 % | -11.69 | +5.20 |
| 弹幕提交 / 秒（含空白时段） | 0 | 104.93 |
| 4轮视频丢帧率 | 0% | 0% |

power完成并通过掉帧/硬解门禁。空弹幕没有持续提交；bursty存在实际Metal提交。WindowServer共享整个桌面，负差值说明背景活动变化较大，不能据此宣称节能百分比。未测物理GPU功率、温度或电池续航。报告 `.build/task-b/local/power-task-b.json`。

网络故障、持续首播等待修复、恢复时延及后续复测见 [Network.md](Network.md)。本轮新增 `diagnostic_privacy.py` 清理测量文本中的绝对路径、凭据头及relay能力URL；`performance_check.py` 补齐 `result=FAIL` 与独立mpv阈值退出门禁，并为独立mpv添加 `--focus-on=never --macos-app-activation-policy=accessory`。

### HEVC隔离复测与最终验证

全部构建结束后，独立mpv HEVC再测一次：约3285帧，VO/decoder增量0/0，0%丢帧，CPU均/峰22.50/30.30%，通过。首轮1.066098%的失败仍保留，当前未稳定复现，不能宣称根因已解决。随后用 `71124e7` 新包 `.build/task-b/app-fixed/满屏.app`（SHA-256 `2f0d1bfe6436b7042c27ade8331c74ee46901de412984428d1cfc8ddca807dab`）播放同一HEVC：约3299帧，实际render_frames_delta=3300，VO/decoder为0/0、0%丢帧、VideoToolbox，CPU均/峰24.83/92.0%，通过。日志/CSV在 `.build/task-b/recheck/`。

精确复测入口（串行，只取HEVC）：

```sh
python3 - <<'PY'
from pathlib import Path
import shutil, sys
sys.path.insert(0, 'scripts')
from performance_check import standalone, run_app
out = Path('.build/task-b/recheck').resolve()
out.mkdir(parents=True, exist_ok=True)
media = Path('.build/perf-media/testsrc2-hevc-4k60.mp4').resolve()
standalone(shutil.which('mpv'), media, 'hevc', out)
binary = Path('.build/task-b/app-fixed/满屏.app/Contents/MacOS/Manping').resolve()
run_app(binary, ['--perf-play-local', str(media)], 'playback-hevc', out, 110)
PY
```

修后 `swift test`：508项、5跳过、0失败（21.788秒）；修前505项、5跳过、0失败。新增3项为MediaRelay预算/慢源/取消回归。Python服务器9项和诊断2项通过；`python3 scripts/privacy_check.py` 为0 findings。构建有既有Swift/AppKit弃用和并发警告，不等于无warning。未发现独立lint配置，Swift编译与tests承担类型检查，另做Python语法及 `git diff --check`。性能、网络、泄漏的未达项不因单元测试通过而消失。

最终索引 `.build/task-b/verification.json`：20轮网络实验全部正常退出且无外部watchdog超时，其中17轮通过各自功能门禁，3轮持续故障未通过；119份测量文本扫描绝对路径和真实凭据值，0发现。仅扫描本次测量文本，不将已签名App当作日志修改。最初按要求执行 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build`，sandbox限制后使用正常构建权限重跑成功；两份独立Release包均通过strict签名验证。未登录、未读真实凭据、未动系统网络、未操作用户鼠标或窗口、未push。

计时：首个可核验UTC记录2026-10-18 13:28:14至最终扫描14:25:49，为57分35秒，包含后续构建、测试、复核和返工；此前环境检查未精确计时，因此这不是完整交付耗时的精确值。用户澄清等待0，人工纠正0；未以这一个任务样本声称角色配置最优或统计首次交付通过率。已发现缺陷与未达项保留在报告，没有用token或吞吐量替代交付结果。

## 任务 B 第二轮：音频饥饿 CPU 与诊断清理（2026-10-19）

环境仍为 MacBookPro18,2 / M1 Max，10 CPU、64 GiB，macOS 27.0.1 (26A434)，Swift 6.4、arm64 Release。最终独立包为 `.build/task-b-v2/final/满屏.app`，源码 `b38eb51`，主程序 SHA-256 `b102ea1881b264abd4fff4ba679e09ed2d097f23d28e9431913303b122178b68`；包内 libmpv SHA-256 `0dbc9892072183222e42b060e852a2e1047e2b47c8b3905d905b02805c0a3624`。ad-hoc 签名、App 隐私扫描、44 个库及 FFmpeg 输入闭包核对均通过。正式 Release 未覆盖、未终止；所有播放都是 quiet、无激活的独立进程。测试期间没有并行编译或编码。

### 同代码、仅替换 libmpv 的对照

前后包均使用 `05bc07b` 的应用代码；主程序编译输入 SHA-256 同为 `707e3f2eb9ccb16028eb7f18bdd65866635484b00b1f6bb6773efe53c11699bb`，仅 libmpv 输入变化，其他 43 个库与 FFmpeg 未变。包路径分别为 `.build/task-b-v2/audio-before/满屏.app` 与 `.build/task-b-v2/audio-after/满屏.app`，最终签名后主程序 SHA-256 分别为 `346aac0df9d5b7cc177f2ad0a83c82d5ed3645083b2bfc166fa23072d3c5a7fa`、`4ce138aba011fe268206792db06fce2ebcebaf6757597af25885945b98bb04b8`；资源 seal 变化会使签名哈希变化。

锁定的 mpv 0.41.0 在 `audio/out/ao_coreaudio.c` 将 `AudioChannelLayout` 传给了 `kAudioOutputUnitProperty_ChannelMap` / Global；本地 SDK 的该属性要求 `SInt32[]`、Input/Output scope。旧日志报 `-50`，随后默认输出回退 AVFoundation。新增 `patches/mpv-0.41.0-coreaudio-channel-layout.patch` 只把这两行改为 `kAudioUnitProperty_AudioChannelLayout` / Input，匹配原有输入 StreamFormat 与 bus 0；保留错误处理和后端 fallback。`12e56ab` 同步固定 patch SHA 与依赖锁，fresh-source 比较确认仅此两行语义变化。

判断标准：必须有实际非 null 音频输出及媒体推进；健康整轮 CPU 不超过前测的 1.2 倍，故障轮 CPU 至少下降 25%；恢复后有限、已知的 `|avsync|` p95 小于 100 ms。它们是本轮工程验收阈值，不是音质或物理显示精度标准。素材为同一份 65 秒 1080p30 H.264/AAC 合成文件，观察 60 秒，故障窗口 5–25 秒，参考码率固定 8,000,000 bps。音量 0 保留音频解码和输出。

| 场景 | 实际 AO 前→后 | 整轮 CPU % 前→后 | buffering 采样 CPU % 前→后 | `|avsync|` p95 ms 前→后 | 功能/音频门禁 |
| --- | --- | ---: | ---: | ---: | --- |
| 健康 | avfoundation→coreaudio | 15.85→13.06 | — | 1220.093→0.049 | 两轮通过 |
| stall | avfoundation→coreaudio | 44.79→15.13 | 105.770→18.262 | 1273.440→1.059 | 两轮自动恢复 |
| 限速 | avfoundation→coreaudio | 43.22→14.81 | 105.777→17.563 | 1120.085→0.507 | 两轮自动恢复 |

CPU 为 `ps` 每秒采样，100% 表示一个逻辑核。整轮包含启动和关闭，不能叫作纯卡顿 CPU；buffering 列只取与 App 标记对齐的样本，时间对齐误差约 1–1.5 秒。按源站故障时间划分的 CPU 均值，stall 为 109.700→17.290%，限速为 109.985→16.980%。健康稳态后段为 12.180→12.580%，没有把启动差异误称为稳态大幅下降。A/V 只统计有音频、推进中、未缓冲的有限已知值；缺值不填 0。健康后测 `|avsync|` 最大值 4.177 ms，stall 为 2.739 ms，限速为 1.796 ms。

两个对照反例保留：旧库强制 `--audio-driver coreaudio` 的 35 秒健康轮没有有效音频，虽然 CPU 为 13.33%，仍判 FAIL、排除优化比较；新库强制 `--audio-driver avfoundation` 的 60 秒 stall 轮功能通过，但整轮 CPU 45.34%、buffering 106.109%、A/V p95 1346.772 ms。该结果支持修正 CoreAudio 初始化，**没有修复 AVFoundation 本体的饥饿回调循环**。未修改生产 `audio-buffer`、`cache-pause`、`cache-pause-wait` 默认值。

另用包内 FFmpeg 从同一视频流生成 48kHz 立体声和 5.1 合成音轨，完成编码后串行观察各 45 秒：

| 输入 | CPU % 前→后 | AO 前→后 | 音频输入→输出声道 前／后 | A/V p95 ms 前→后 | 结果 |
| --- | ---: | --- | --- | ---: | --- |
| 立体声 | 16.79→13.43 | avfoundation→coreaudio | 2→2／2→2 | 1206.767→0.052 | 通过 |
| 5.1 | 17.35→14.19 | avfoundation→coreaudio | 6→6／6→2 | 1106.790→0.066 | 通过当前设备协商检查 |

未强制双声道；5.1 后测由 CoreAudio 按当前设备协商为两声道。没有耳听音质、实体 5.1 声道映射、AirPods、蓝牙、独占输出或热插拔实测。代码复核确认默认设备/UID、设备选择、hotplug 与 exclusive 分流均未修改；不能据此宣称硬件切换已通过。

完整 12 轮索引 `.build/task-b-v2/audio-comparison.json`，各轮 CSV/标量和阶段汇总在对应 `audio-before-*`、`audio-after-*`、`audio-channels/` 目录。以下单轮命令适用于包含媒体隔离证据的最终包：

```sh
python3 scripts/network_stability_check.py --app <APP> \
  --media .build/perf-media/testsrc2-h264-1080p30.mp4 \
  --output .build/<NEW_DIR> --origins single --scenarios stall --seconds 60
# 对照后端：额外传 --audio-driver avfoundation 或 --audio-driver coreaudio
# 仅诊断调参：--audio-buffer 0.1..2 / --cache-pause-wait 0.1..5
```

历史 A/B 使用 `05bc07b` 当时的 runner；这两个旧包不输出后来 `13eb526` 新增的媒体隔离证据，用当前严格 runner 直接复跑会判 FAIL，不能将其误判为播放退化。历史数字保留为存档；新的安全 A/B 应使用当前隔离代码分别构建两个库版本的包，不应为旧包放宽当前门禁或用于匿名实网。

### 044、010、108、110 的处理边界

- `044`：`862d289` 将 PGC tick 的整份 `MacSettings.load` 改为注入当前 AppModel 内存设置的弱引用 closure；应用内设置变化仍立即生效，没有把读取时机推迟到下一次播放。
- `010`：`f3a6d34` 将 Markdown/comment/inline 解析移入 View 自有、有界缓存，解析结果不保存 seek closure，当前交互闭包继续由 View 提供。三项单测验证相同文本 100 次访问只解析一次，文本、seekable、duration 变化会失效；单个 source slot 上限 512 KiB、inline 最多 256 项，不能解释为整个缓存 RSS 严格小于 512 KiB。没有调用真实 AI，也没有把 parser 单测当成流式 UI CPU 实测。
- `108`：`a197c74` 只在诊断模式读取 hwdec、性能/媒体属性、shader passes 与事件数组；正常时间/audio-pts 平滑时钟、cache/state/EOF 和 gamma/aspect 保留。此项通过引用与调用路径复核，没有单独给出正常模式 CPU 降幅。
- `110`：无人消费的 Shadowsocks Stats/byte counters/onEvent 整链删除；真实 health/probe/rebuild/onRebuilt 和同步机制保留。没有把回环直连结果推广为 Shadowsocks 性能结论。

本轮没有重跑长轮次 vmmap/leaks；上一轮记录的系统/框架残留和 RSS 增长没有因此被宣称解决。最终网络资源回落与 4K60 验收另见下述最终实测及 [Network.md](Network.md) 第二轮记录。

### 最终 4K60 复测（同一 b38eb51 最终包）

```sh
python3 scripts/performance_check.py --only playback \
  --app .build/task-b-v2/final/满屏.app --media-dir .build/perf-media \
  --output .build/task-b-v2/playback-final --generate-media
```

两份现有 60 秒素材未重新编码。窗口 1638×850 pt、scale 2、120Hz，实际 FBO 2460×1384，与上一轮任务 B 一致；是 4K 源解码验收，未证明原生 4K 输出或物理呈现时间。门禁仍为 5 秒预热后 VO+decoder 掉帧率 <0.1%、VideoToolbox、渲染推进。

| 素材 | 预热后 CFR 估计帧数 | 渲染帧增量 | VO/decoder 掉帧 | 掉帧率 | 硬解/fps | CPU 均/峰 % | RSS 峰 MiB | 结果 |
| --- | ---: | ---: | --- | ---: | --- | ---: | ---: | --- |
| h264 | 3299.0 | 3298 | 0/0 | 0.000000% | videotoolbox/60.000 | 20.64/104.8 | 253.80 | PASS |
| hevc | 3297.0 | 3296 | 0/0 | 0.000000% | videotoolbox/60.000 | 20.40/97.9 | 301.14 | PASS |

`performance_check` 退出 0，两轮均含 PERF complete、无 FAIL。CPU 取整轮 0.5 秒 ps 采样，掉帧只取预热后计数差。上一轮任务 B 相同窗口记录 CPU 19.15/19.61%，本轮为 20.64/20.40%，约高 7.8%/4.0%；源码及测量时刻不同，不能归因于单一补丁，也不据此声称正常播放 CPU 下降。相同代码的额外 H.264 对照用于核对此差异。

原始日志/CSV 与汇总 `.build/task-b-v2/playback-final/summary.json`。完整网络矩阵 28/28 的逐轮数字、资源限制、匿名实网失败尝试和清理保留项见 [Network.md](Network.md) 第二轮章节。

补充同代码 H.264 对照：使用上述 audio-before/audio-after 两包，相同应用编译输入、相同 4K60 本地素材和 FBO，先原库后候选库串行各一轮。两轮均 VideoToolbox、预热后 VO/decoder=0/0、result=PASS；整轮 CPU 20.009→19.909%，10–55 秒观察段 18.710→18.234%（各 88 个 ps 样本）。这组相邻对照未见正常 H.264 CPU 成本增加，不证明所有环境下必然下降。证据 `.build/task-b-v2/healthy-4k-control/summary.json`；调用现有 performance_check.run_app，参数为 `--perf-play-local .build/perf-media/testsrc2-h264-4k60.mp4`。

## 第三轮审查后的诊断证据（2026-10-19）

本轮修复呈现预期、节点限制与终态验收，未修改 renderer pacing、设备选择或 libmpv 输入。最终应用源码 `8ee2df0`，独立包 `.build/task-b-v3/final-v3/满屏.app`，主程序 SHA-256 `d326a50edaf437d0370a7efc18ff96f5367b50bf3677111131ce1f5aff280a60`，libmpv 仍为 `0dbc9892072183222e42b060e852a2e1047e2b47c8b3905d905b02805c0a3624`。包从干净 detached commit 构建；主工作区保留的外部 M8 未完成源码另行导致构建失败，没有进入该包。输入闭包、签名与 privacy gate 均通过，详情和限制见 [Network.md](Network.md) 第三轮。

原 `82a9f19` 包虽完成旧 28 轮，但新增的精确单帧反例在 28.023 秒误终止：首个可见 tick 前唯一内容帧已经呈现，旧进展判据却把它作为等待基线。最小修复改用前一次采样帧数，保留这段时间内的新帧证据。相同单帧视频加连续 AAC、本地 healthy 200 Mbps、45 秒重跑，帧数从首个 visible sample 起保持 4，媒体推进到 44.775 秒，无 stall、retry 或 terminal；静止画面不再依赖额外 layout 重绘维持健康。Core 回归同时保留恢复时无新帧必须等待的条件。

同一新包完成高速单帧 1 项、隐藏/隐藏中换会话 2 项、受限 direct 恢复 2 项，以及原 28 轮矩阵，合计 33 项通过，测试期间无并行 build/encode。隐藏仅操作本次 quiet fixture 的 view，不代表实际用户窗口最小化/小窗/全屏实测。终态计时取真实引擎和本地源站全部 quiet 的首次观察，不使用暂态 first_error；7 个矩阵终止 case 加两个 direct 定向，在首次 quiet 至最终 origin snapshot 请求/字节均恒定、active=0。

这组实验验证功能与停止收敛，不新增 CPU、掉帧、长期 RSS 或物理呈现性能结论。三个 profiling case 不进入 CPU 比较；旧 Player/Surface/layer 在 drain 后为 0，也不等同底层内存完全回收。本轮未重跑 4K60、vmmap/leaks 或长循环，前述历史结论与限制保留。逐样本、CPU CSV 和命令在 `.build/task-b-v3/`，最终索引为 `network-final-report-v3.json` 与 `implementation-report.json`。


## 2026-10-28：Linux 云环境核心算法实测

本轮在 Linux x86_64 云环境直接编译生产源码中的 AI 流式解析、字幕清理和时间码逻辑。服务器为 AMD EPYC 9V74，CPU 配额 4 核、内存上限 16 GiB；Swift 6.2.4、Swift 6 严格并发模式、Release 优化。工具链镜像固定为 `swift:6.2@sha256:e508ef1e4be68087f720de622b91cbf1e32799a7aa96134b35e6f1a1d656db7a`。

基线是 `57d408f`：仅将现有纯逻辑移到独立文件并增加测试入口，没有改变被测算法。候选与基线使用同一基准程序、同一输入、同一容器，每个场景预热一次后串行计时 15 次；构建、测试和输入生成均在计时外，测量期间没有并行编译。下表为耗时中位数，单位 ms；原始 150 个样本见 [CSV](evidence/cloud-core-2026-10-28.csv)。

| 场景 | 修改前 ms | 修改后 ms | 速度比 |
| --- | ---: | ---: | ---: |
| 128 KiB SSE 单行，128 B 分块 | 1092.710 | 12.071 | 90.53× |
| 4000 条 SSE 事件，单块送达 | 52.564 | 40.419 | 1.30× |
| 4000 条 SSE 事件，128 B 分块 | 39.901 | 37.868 | 1.05× |
| 4096 行多行 SSE 事件 | 10.042 | 3.209 | 3.13× |
| 5000 条中英文字幕清理 | 718.066 | 66.829 | 10.74× |

普通短消息分块场景仅约 5% 的变化，首轮 7 次采样时基本持平，因此不将它解读为稳定的普遍收益。长行场景用于验证碎片化输入的最差情况改善，不代表所有 AI 回答都会快 90 倍。时间是本机核心算法耗时，不包含模型生成、网络或 UI；没有测量 Mac 的硬解、Metal 帧率、GPU、能耗或整机 RSS。

### 改动及正确性验证

- 流式解析记住已经扫描的位置，每个分块仅搜索新增字节，并在一个分块处理完后统一移除已消费内容；多行事件的大小改为增量计数。避免长行反复扫描、成批消息反复搬移和逐次遍历已缓存的事件行。
- 同时检查完整行、未完成行和事件（包含行间插入的换行）的 1 MiB 上限，保留总响应 16 MiB 上限。原实现只检查分块处理后的残余内容，完整的超长行／事件可绕过上限。
- CR 立即结束一行，跨分块的 CRLF 只消费一次。修复 CR 结尾的消息要等下一块或 EOF 才显示的问题，保留 SSE 完整结束标记要求和 Ollama 最后一行无换行的行为。
- 字幕清理复用不可变的正则与字符集合，先过滤无效时间再排序。原先 `[10, NaN, 0]` 的输入会错误合并成从 10 秒开始的 `late early`；修后输出按 0、10 秒排列，保留各自原始区间。
- 拒绝时间码累乘溢出，例如 `1e308:00`，避免返回无穷大。

新增测试在修改前有 6 个用例失败（9 条断言），修后 **18/18 Swift 核心测试通过**，覆盖五种流式协议、Unicode 任意分块、CR/LF/CRLF、大小边界、错误回执、截断、字幕原始区间和异常时间。现有 Python 检查 **12 + 7 项通过**。全部离线，不调用账号接口或付费 AI。基准程序核对输出字节数，字幕语义由回归测试核对；它不替代完整 App 测试。

### 持续验证与后续打磨顺序

`.github/workflows/build.yml` 新增 Linux `portable-core` 作业，直接复制并编译四个生产源文件，不使用重新实现的算法或业务 mock。`MANPING_PORTABLE_CORE` 仅隔离 Apple 本地模型的系统不可用原因查询；正常 Mac App 仍使用原实现。原来的完整 Mac 构建与测试作业保留，但仍取决于 runner 是否安装 Xcode 27。 隐私 CI 在 PR 事件下检出实际提交 SHA，避免把 GitHub 临时合并提交的系统 committer 身份误报为项目作者；仍扫描实际提交的完整历史，校验规则不放宽。

后续优先在 Apple Silicon Mac 上复验 [KnownIssues](KnownIssues.md) 已记录的热门页滚动长尾、播放器反复起停后的 RSS 趋势、真实弱网下的首帧时间与恢复。密集弹幕的 CPU／帧率应单独取样后再决定优化点。本轮未改动 mpv、shader、Metal 渲染算法或画质，也不将这些尚未实测的项目标为通过。

## 外接电视 60 Hz：节奏、弹幕与全屏留白（2026-11-01）

### 环境、方法与边界

MacBookPro18,2 / M1 Max、64 GiB、macOS 27.0.1 (26A434)、Swift 6.4.2、arm64 Debug（不是 Release）。基线为 `200ae754`，仅加报告中的屏幕定位、A/V 和窗口信息，不改基线渲染。复用 `/Applications/满屏.app` 的本地运行库模板，libmpv SHA-256 为 `37043ada2c30d8177499e793751ff1f7476a98d77e5131b8c360fa43795ce652`；没有重新编译或替换 mpv，也未改发布包。依赖从本机缓存离线复制到本 worktree，所有编译、编码均在采样前完成，测量串行运行。未联网、未请求账号、未移动鼠标或改系统/电视设置。桌面其它进程未受控，未采集 GPU 功率、能耗或物理亮度。

实际读到两块屏：内建 2056×1329 pt、2×、最高/标称 120 Hz；HISENSE-TV `(2056,135,1920,1080)`、2×、最高/标称 **60 Hz**，EDR current 1.2、potential 7.7487。主表全部在电视上，舞台 1920×1080 pt，mpv FBO **3840×2160**。quiet accessory 模式不可靠地进入原生全屏 Space，故新增仅 fixture 可用的 `stage-fullscreen` 动作：不激活窗口，以无边框窗口覆盖本屏并使用生产的 immersive 布局。**这是全尺寸沉浸舞台测试，不是原生进出全屏转场验收**。未操作用户原有 Release 进程。

本地素材来自已有 `docs/media/.assets/vod.mp4`（1920×1080、30 fps、无音频），加入 48 kHz AAC 正弦音轨、截取 38 s；24/25 fps 版经 VideoToolbox 转为 CFR。是 1080p 源、4K 输出，不冒称 4K 源解码验收，也没有耳听音质。每轮报告 32 s：0.2 s 移到电视，1 s 设置平滑开关，8 s 进入全尺寸舞台，11 s 注入 600 条合成弹幕。**13–32 s** 的 20 个秒级样本为稳态窗口（媒体约第 8–27 秒）；累计计数仍保留启动和布局切换。P95 使用 nearest-rank `ceil(0.95*n)-1`；缺失的 mpv 属性标作 N/A，绝不当成 0。最后一轮将 fixture 播放报告切到 `MemoryPreferences`，避免上一轮的开关污染下一轮或写入应用偏好。

原始报告/日志仅在 `.build/tv60/`，最终主表为 `checked-tv-{24,25,30}-{0,1}.json`，换屏/截图为 `checked-transitions.json`，内建默认关闭为 `checked-internal-30-default.json`，PERF 为 `checked-perf-tv.log`。最终采样包主程序 SHA-256 `44d1505c9d9961346b39b87d06a4b8d8f986c22dd06b71389634797affb1d6c2`。额外首轮、截图轮、早期非隔离/隔离轮（`isolated-*`）、换屏轮和失败的无 `go` 启动轮均保留，没有混入主表。早期隔离包 SHA `45d78f3ff3add90dcfdc131769d5a13591580b0662e6cd3b2eae879ebac8831e`，副本 `.build/tv60/measured.app`；最终补齐了 NEXT_FRAME_INFO→render 间竞态的无等待保证，以及非 1/4/5 模式与原有滚动语义一致的判定后，重新编译并重跑了整张主表、换屏、内建和 PERF。

### 1a–1c：mpv 显示同步原型，默认保持关闭

本机 mpv 0.41.0 的 `options/options.c:185,252` 确认正式名称是 **`display-fps-override`**，`override-display-fps` 只是旧名 alias。`VideoSurface` 在与 CVDisplayLink 换屏相同的位置更新覆盖值；取当前 link 的有理数周期，缺失时才用屏幕 maximumFPS，保留 59.94 而非四舍五入成 60。调用通过播放器的串行 command queue，**不在 CGL/gate 内调用普通 mpv client API**。

设置 › 播放增加「画面平滑」：开启为 `video-sync=display-resample`、`interpolation=yes`、`tscale=oversample`；关闭仍是 audio/no。按 `render.h` 的 NEXT_FRAME_INFO / BLOCK_VSYNC 契约，开启时每个 CVDisplayLink tick 都驱动 render（包括重复帧），布局和 250 ms 保活 timer 不提前消费 display-sync 帧；swap 在下一个 vsync 报告。停止/隐藏时异步补报最后一个 swap，避免等待已取消的下一次 vsync。全程保留 CGL→gate 锁顺序，进入 CA display 前释放双锁，不启用 ADVANCED_CONTROL 的额外死锁承诺。

`video-timing-offset=0` **继续保留**：它只影响 audio 同步，避免 render 在 UI 共用的锁内等待；display-sync 不使用该偏移，改由 vsync 泵约束。render 显式不做 target-time 等待（audio 已由 offset=0 保证帧到期才入队），不依赖可能在 get_info→render 之间变化的帧标志来决定是否等待。平滑模式的播放中截图在下一次 draw 内 blit 当前 CA FBO，不再额外调用 mpv render 去消费下一帧；原有关闭模式的离屏截图路径保留。

| CFR / 平滑 | VO 总数 / 稳态增量 | decoder 总数 | mistimed 总数 / 稳态增量 | displayFps / 实测 estimated Hz（末样本） | vsyncJitter（末样本，无量纲） | 稳态 \|A/V\| P95 / 最大 ms |
| --- | ---: | ---: | --- | --- | ---: | ---: |
| 24 / 关 | 0 / 0 | 0 | N/A | 60 / N/A | N/A | 13.461 / 18.830 |
| 24 / 开 | **2 / 0** | 0 | 4 / 0 | 60 / 59.9944 | 0.09339 | 1.172 / 1.247 |
| 25 / 关 | 0 / 0 | 0 | N/A | 60 / N/A | N/A | 9.395 / 11.229 |
| 25 / 开 | 0 / 0 | 0 | 3 / 0 | 60 / 59.9985 | 0.09024 | 4.405 / 5.605 |
| 30 / 关 | 0 / 0 | 0 | N/A | 60 / N/A | N/A | 4.488 / 5.551 |
| 30 / 开 | 0 / 0 | 0 | 3 / 0 | 60 / 59.9935 | 0.07982 | 4.589 / 5.833 |

三组开关稳态均无新增视频丢帧；**开启时仍有启动 mistimed，最终 24 fps 有 2 次启动 VO 掉帧，不能确认“无额外掉帧”**，故默认关闭。前一轮 `isolated-*` 的 24/25/30 开启分别为 VO 0/0/2、mistimed 3/3/3，稳态增量同为 0；启动结果有波动，不挑选零掉帧的轮次作默认开启依据。另一次非隔离的 24 fps 开启轮（含 22 s 截图）累计 6 VO / 10 mistimed、末端 estimated 59.5235 Hz、jitter 0.14483；保留该不稳定反例，不因主表成功而宣称长期稳定。截图轮关闭模式在 22–23 s 增加 4/4/5 个 VO（24/25/30 fps），因此截图轮不作纯稳态 A/B；六次截图均成功得到正向的 1920×1080 PNG，平滑模式的 FBO-copy 路径也有实际出图证据。

插值结论：**不做“仅整数倍才开插值”的 gate**。60/24=2.5、60/25=2.4 恰是需要处理不均匀 cadence 的场景，反而不应排除；30→60 或 24→120 的整数倍理想情况下只需等次重复。`oversample` 比 linear/其它卷积核更少混合（源码 `video/out/gpu/video.c:3645–3655` 按每个刷新区间的帧覆盖比例钳位），整倍数理想相位下系数为 0/1，但相位漂移时仍可能混合边界，不能保证永不变软。保留 mpv 默认 1% interpolation-threshold（接近 1:1 时自动关闭），不基于有噪声的 estimated-vf-fps / 未调整倍速的值反复切换 shader。可选项说明明确适用 60 Hz 的 24/25 fps，可能变软，直播、VFR、直通音频或音画异常时关闭；这些场景没有实测。

### 2a–2g：弹幕

- **诊断**：`dmMotion` 现在只在 drawable 的 presented handler 且 presentedTime>0 后计入。速度比例仍使用放置时的 targetPresentationTimestamp，帧间隔/jitter 改用 Metal 的实际呈现时间。`frameSkippedInFlight` / `frameSkippedRender` 分别统计信号量满和编码/缓冲失败；GPU completion error 另计 `frameGPUFailures` 并重建失效 atlas 计划。presentedTime=0 记 `frameNotPresented` / `unconfirmedPresents`，可能是遮挡或系统不提供确认，**不能直接等同 GPU 错误或物理掉帧**。PERF 同时输出 submits、实际确认的 presents、两种 skip、GPU error 和未确认数，不再把提交次数冒称上屏次数。
- **换屏/频率**：监听所在窗口的 didChangeScreenNotification，重新 publish（即使同为 2×）；帧率有上限时 minimum=maximum=preferred，低于 60 Hz 的屏幕也不会请求高于 maximum 的 minimum。35 s 定向轮暂停/恢复、seek、电视→内建→电视、平滑开关和截图全部完成、error 为空。屏幕证据当次即变为 60→120→60 Hz，mpv 的秒级读回在下一样本确认；弹幕确认帧率在换屏后为 112.1→120→117，再回到约 60。短时换屏仍有未确认帧和视频计数变化，不是零丢帧转场保证。
- **匀速**：不是把音频采样误差硬加到位置，也不取整滚动 x。仍用 targetPresentationTimestamp，纠偏上限仍 ±4%，但速度本身以 0.5 s 的指数过程连续变化，小偏差约 3 s 收敛（原约 1.5 s）；位置是该速度的积分，样本边界处速度连续。暂停、seek、大漂移/卡顿的冻结/重置语义保留。更慢吸收量化噪声是为了避免电视 MEMC 在每次 100 ms 音频采样时看到突变运动矢量，不是新增延迟缓冲。
- **速度**：仅 maximumFPS≤60 且舞台宽于 1280 pt 时，把所有滚动行的穿越时长乘 `width/1280`；窗口 ≤1280 pt、120 Hz 屏的速度策略不变。1920 pt / 默认速度从 8 s 改为 12 s，300 pt 长的行约从 277.5→185 pt/s（60 Hz 下 4.625→3.083 pt/帧）。这是**舞台宽度部分 ≤160 pt/媒体秒**的上限，不是对任意长文本的绝对 160 pt/s 上限；统一因子保证原有 lane 防追尾关系，lane 会按延长后的时长重排，固定顶/底行仍停留 8 s。0.5–2× 弹幕速度照常乘入，不与播放倍速混为一谈。
- **字体**：自动样式在 ≤60 Hz 使用实心描边、无模糊阴影，>60 Hz 保留旧描边+3 pt 模糊阴影；可在设置 › 弹幕选择自动/描边/描边与阴影。y 按**显示器物理像素**对齐，滚动 x 保留亚像素。1× backing 的 atlas 按 2× 光栅化，几何仍按显示器 scale 换算，不能把 2× raster scale 当作 drawable scale；本机没有 1× 屏，此路径仅单测。沿用单次 linear 采样以稳定亚像素滚动，纹理 mipmapped=false，只有 mip 0，不加入额外 mipmap 或第二重模糊。
- **HDR**：弹幕是 bgra8Unorm、sRGB、wantsExtendedDynamicRangeContent=false，明确限定 SDR 白，和视频层的 EDR 独立；displaySyncEnabled=true、maximumDrawableCount=3 与 inFlight 的 3 个槽一致。电视 HDR 模式下本轮素材为 SDR，未用光度计或 HDR 源测量 Mini-LED 光晕，不能保证电视不做自己的局部调光或 MEMC。
- **背景负载**：StageAmbientRenderer 是每张封面一次的 128 px 静态 CI 图，不从视频采样、无每帧 CI 重绘。纯黑时分支完全不挂载 PlayerStageBackdrop，因而没有氛围图加载、CI 任务或暗角层；不是把仍在渲染的背景 opacity 设 0。窗口/选择氛围色时仍使用原缓存和强省电降级。未采 GPU watts，不声称节能百分比。

| 主表稳态弹幕（13–32 s） | 确认 fps 范围 | 最大确认间隔 ms | 速度比例 RMS 最大值 | 全轮 inFlight / render skip / GPU error | 全轮未确认 present |
| --- | --- | ---: | ---: | --- | ---: |
| 24 / 关 | 59–60 | 33.3 | 0.003 | 0 / 0 / 0 | 9 |
| 24 / 开 | 59–60 | 33.3 | 0.005 | 0 / 0 / 0 | 10 |
| 25 / 关 | 60 | 16.7 | 0.003 | 0 / 0 / 0 | 7 |
| 25 / 开 | 59–60 | 33.3 | 0.013 | 0 / 0 / 0 | 9 |
| 30 / 关 | 59–60 | 33.3 | 0.007 | 0 / 0 / 0 | 10 |
| 30 / 开 | 59–60 | 33.3 | 0.005 | 0 / 0 / 0 | 7 |

RMS 包括允许的缓慢时钟纠偏，非“相邻步长差”；主表最大编码 CPU 峰值 11.725 ms（24/关）；前一隔离轮 25/开曾到 14.203 ms，同样保留，不把它剔除为噪声。60 Hz 下仍有一次刷新间隔变成 33.3 ms 的情况，不宣称完美无掉帧。新探针揭示真实 present 的间隙；旧基线在 present 前计数，不能拿旧“60/120 fps、0 jitter”直接证明新探针变差或改善。

可对照的纯算法实验直接编译基线/候选 `DanmakuClock.swift`：600 个等间隔 60 Hz target，100 ms 一次交替 ±120 ms 误差，280 pt/s 保守原始速度，包含全部样本边界：

```text
before: max_adjacent_step_delta_pt=0.373333333 min_step_pt=4.480000000 max_step_pt=4.853333333 final_error_ms=-4.000000
after:  max_adjacent_step_delta_pt=0.007109812 min_step_pt=4.635405442 max_step_pt=4.683481450 final_error_ms=-0.408150
```

这验证纠偏不再产生速度阶跃，不能代替肉眼 MEMC 验收。电视旧基线（30 fps+AAC）舞台只有 1835×1050 pt、FBO3670×2064，VO/decoder=0，displayFps/mistimed/jitter 不可用；新覆盖值实测读回 60。内建基线为 1835×1080 pt、旧探针 120 fps；候选默认关闭，2056×1329 pt、FBO4112×2314、VO/decoder=0，实际确认 117–120 fps、最长20.8 ms、全轮19个未确认 present；前一隔离轮最长16.7 ms、23个未确认 present，均保留。尺寸与探针口径不同，**没有证明物理 120 Hz 完全无回归**；源代码策略保留该屏速度和阴影，仅共享时钟连续性与诊断/SDR 修正。

另用实际 PERF 本地播放路径在电视全尺寸跑完 38 s 文件（没有 demo 的二次 load）：

```text
PERF playback DANMAKU submits_delta=1986 elapsed_s=33.110 presents_per_s=59.98 presents_delta=1986 skipped_inflight=0 skipped_render=0 gpu_failures=0 unconfirmed_presents=0 lines=39 enabled=yes
PERF playback DISPLAY edr=false deep=false current=1.2 mappedHeadroom=1.2 potential=7.748689651489258 scale=2.0 refreshHz=60.0
PERF playback END file=30-audio.mp4 start_s=5.067 end_s=38.133 expected_cfr_frames=992.0 vo_drop_delta=0 decoder_drop_delta=0 total_drop_pct=0.000000 hwdec_current=videotoolbox estimated_vf_fps=29.126 threshold_pct=0.1 result=PASS
PERF complete
```

### 3、4：全屏留白与使用建议

设置 › 播放 ›「全屏时画面四周」默认「纯黑」，可选「氛围色」。视频、番剧和直播页都显式传入 immersive 与同一设置；黑色是 Color.black、无暗角、没有挂载氛围 renderer。窗口模式不变。设计规范同步更新；电视建议见 [KnownIssues](KnownIssues.md#外接电视的小建议)：先关闭 MEMC、使用游戏/PC模式、确认60 Hz，HDR光晕可试较低弹幕不透明度。这里不改系统/电视选项。

### 复现与验证

只运行新增/直接受影响的测试，完整 swift build / swift test 由主会话执行，本轮不能代签全套 769 项验收。定向 66 Core + 6 App 项、0失败，覆盖设置默认/持久化、时钟边界步长、宽度速度上限/固定行寿命、59.94 Hz 换算、1× 超采样、实际 present 探针计数、全屏背景选择以及既有防碰撞/导航/省电逻辑。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test --skip-update --disable-automatic-resolution \
  --filter 'Danmaku|DisplayRefreshRateTests|M7SettingsTests|M7MpvRuntimeTests|PowerPolicyTests|CoreTests.testDanmaku|M7PlaybackNavigationTests|NavigationTests'
# 上面的定向测试已编译 Debug app；这里只封装，不另跑完整 build。
MANPING_SIGN_IDENTITY=- python3 scripts/build_debug_app.py --no-build --template /Applications/满屏.app
mkdir -p .build/tv60/candidate-demo; touch .build/tv60/candidate-demo/go
# FPS=24/25/30，ON=0/1；媒体按前述方法离线生成。
MANPING_DEMO_SCENE=hero MANPING_DEMO_OUT="$PWD/.build/tv60/candidate-demo" \
MANPING_DEMO_MEDIA="$PWD/.build/tv60/${FPS}-audio.mp4" \
'.build/ui/满屏 Debug.app/Contents/MacOS/Manping' --ui-fixture --ui-quiet \
  --ui-playback-report "$PWD/.build/tv60/reproduce-${FPS}-${ON}.json" --ui-report-seconds 32 \
  --ui-report-actions "0.2:screen=4,1:smooth-motion=${ON},8:stage-fullscreen,11:danmaku-sample"
```

屏幕 ID 4/1 是本轮枚举结果，别的机器须先查自己的屏幕，不能照抄。封装脚本的 `--no-build` 会诚实标记 source freshness unverified；它没有运行完整 build，也未用该包做发布/新鲜度截图门禁。尚需主会话全量验证、独立渲染并发审查和用户实际观看：原生全屏转场、120 Hz 对照、HDR 源、不同长度/颜色弹幕、MEMC/像素响应、直播/VFR、音频直通、长时间 A/V 与 GPU 负载。当前结论为 **ESCALATE：实现和定向证据已交付，未完成这些物理/全量验收，不把平滑默认打开**。

## 2026-12-26 界面、缓存与播放复测

基线为 `aed233d`。M1 Max、macOS 27.2.1、Xcode 27.3，Swift Release、arm64。使用同一份已封装的 libmpv 和 FFmpeg，测试程序使用独立 Bundle ID、临时数据和本地合成视频。窗口测量串行执行，未替换已安装的 App。下面分别说明测到的时间和未覆盖的环节。

### 图片缓存与下载记录

| 操作 | 改动前 | 改动后 |
| --- | ---: | ---: |
| 64 MiB 图片缓存给一张 4K 图片腾出空间 | 382.68 ms | 0.96 ms |
| 依次插入 1,000 个 512 × 288 封面条目 | 6.96 ms | 1.01 ms |
| 20,000 次热缓存命中 | 6.46 ms | 7.09 ms |
| 创建 100 条下载记录并生成列表 | 30.30 ms | 1.36 ms |
| 100 条记录中逐次更新 10 条状态并刷新列表 | 11.68 ms | 3.15 ms |
| 重新打开数据库并恢复 100 条未完成任务 | 36.38 ms | 2.61 ms |

- 图片测试从本轮调整前后的 `DecodedImageMemory` 取相同接口，独立优化编译，预热后交替 5 对取中位数。4,096 个 64 × 64 条目占满预算后插入 3,840 × 2,160 图片，需要淘汰 2,025 个条目。每种尺寸复用同一 CGImage，单独量缓存操作，排除下载、解码和大量不同位图的实际释放成本。按最近访问顺序直接找到要淘汰的条目，避免每次持锁遍历整个字典。单纯热读略慢，换来批量淘汰耗时缩短。
- 下载测试从原提交和工作区分别取 `DownloadStore`、记录及选项定义，在临时 SQLite 文件上按对应列表操作独立编译。每轮创建 100 个不同 ID，写入后验证顺序和数量，重启后检查同一组 ID 全部标为中断。预热后交替 7 对取中位数。批量创建和恢复共用事务，进度更新保留其他行的内存状态。这里不包含网络传输和合并耗时。
- 本机复测脚本、各轮原始值与中位数分别留在 `.build/polish/lru/` 和 `.build/polish/store/`，未打入程序。

### 120 Hz 列表滚动

同一台机器，窗口 1,280 × 850 pt、2×，每页 600 项，按 2,400 pt/s 滚动。每个页面交替启动原版和本轮各 3 次，每次预热 2 秒后记录 18 秒。8 张 1,280 × 720 JPEG 对应 600 个不同键，复用生产解码、缓存和网格显示路径，原始压缩数据来自内存。指针留在窗口内，由应用滚动自己的 NSClipView，无系统输入模拟。

| 页面 | 进程 CPU | 采样 RSS 峰值（MiB） | 显示回调/秒 | 回调间隔 P99（ms） | 主线程忙时 P99（ms） | 错失刷新比例 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 推荐 | 89.39 → 57.44% | 406.66 → 289.91 | 119.47 → 119.06 | 14.15 → 13.23 | 12.40 → 8.13 | 0.46 → 0.79% |
| 热门 | 89.28 → 57.06% | 405.08 → 289.34 | 119.34 → 119.36 | 14.21 → 13.01 | 12.59 → 8.16 | 0.56 → 0.56% |
| 搜索 | 74.33 → 51.81% | 373.44 → 296.34 | 119.73 → 119.89 | 8.88 → 8.52 | 8.40 → 7.53 | 0.23 → 0.09% |

表内各指标取三轮中位数。CPU 取滚动阶段进程累计 CPU 时间的增量除以实际时间，单核满载为 100%。RSS 约每 0.6 秒采一次，短暂峰值可能漏采。显示回调按实际到达时间计，错失刷新按相邻时间戳计，均无法证明屏幕逐帧呈现。

首轮只缩小封面并加入响应式布局，推荐和热门分别从 119.50、119.45 降至 114.56、114.45 次/秒。后续限制同一批中等尺寸图片同时解码，读盘与下载仍可并发，只对需要显示添加日期的卡片做布局回退，并减少重复按钮和缓存锁内遍历。表中使用所有修复一起启用的版本，未将收益归于某一项改动。推荐页仍少 0.41 次回调/秒，三轮中最长回调间隔为 25.45 ms，热门为 25.08 ms，搜索为 21.92 ms。

复测时给 `--before` 和 `--after` 传入各自的 Release 测试包，使用全新输出目录。原始结果在 `.build/polish/ab/` 和 `.build/polish/lru-ab/`，新程序 SHA-256 前缀为 `60da2c4450afdb2d`。同包 46 个 Mach-O 文件均为 arm64，44 个动态库与 FFmpeg 的哈希和原发行包一致，独立标识及签名已检查。

```sh
for page in recommended popular search; do
  python3 scripts/scroll_fps_compare.py --before "$BEFORE" --after "$AFTER" \
    --pairs 3 --label "$page" --output "$OUT" -- \
    --page "$page" --hz 120 --covers pipeline --pointer over --seconds 18 --resources
done
```

### 4K 起停与闲置回收

本地 H.264 4K60 循环 300 次，每次确认媒体时钟和渲染帧都有推进后关闭播放器，含 95 秒闲置观察共 432.3 秒。每 25 次在关闭状态用 `vmmap` 采样。默认缓存时限没有改动，也没有调用强制释放。

| 阶段 | RSS（MiB） | Physical footprint（MiB） | DefaultMalloc 活跃（MiB） | IOSurface 驻留（MiB） | IOAccelerator graphics 驻留（MiB） |
| --- | ---: | ---: | ---: | ---: | ---: |
| 第 25 次 | 305.09 | 419.6 | 53.0 | 18.1 | 185.0 |
| 第 100 次 | 309.12 | 378.8 | 53.9 | 18.1 | 171.4 |
| 第 200 次 | 309.73 | 395.7 | 55.5 | 18.1 | 187.5 |
| 第 300 次 | 311.41 | 400.0 | 56.9 | 18.1 | 190.2 |
| 闲置约 47 秒 | 308.75 | 364.3 | 55.4 | 18.1 | 172.0 |
| 闲置 95 秒 | 未采 | 129.2 | 40.9 | 4.89 | 1.77 |

- 旧播放器始终为 0，池复用 299 次。在关闭约 0.25 秒时还有 1 个 Surface，闲置时为 0。按实际对象身份去重后，300 条指向渲染层的引用对应同一个 VideoLayer。新日志用 `retained_video_layers` 表示对象数，单独保留 `retained_layer_references` 便于对照旧报告。
- 第 25 至第 300 次间 RSS 增加 6.32 MiB，DefaultMalloc 活跃增加 3.9 MiB。过了默认 90 秒缓存时限后，footprint 比第 300 次低 270.8 MiB。不同指标不能直接相加，短期回落也不能证明长期没有增长。
- `leaks` 在闲置检查阶段报告了 4 个 80 字节分配，合计 320 字节。采集脚本成功退出只表示完成了诊断。原始记录在 `.build/polish/memory/`。可用 `python3 scripts/memory_check.py --app "$AFTER" --iterations 300 --observe-pool-expiry --output "$OUT"` 把最后两个检查点之间的观察延至 95 秒，保留原有应答和超时检查。

### 4K60 播放和 60 Hz 回调

两种本地编码各运行 60 秒，启用 VideoToolbox 和高质量播放配置，关闭弹幕。使用既定的 5 秒预热和掉帧率低于 0.1% 的目标。初次集成构建两种编码的显示和解码丢帧均为 0。本轮测试包单独复测结果如下。

| 编码 | 预热后预计帧数 | 显示丢帧 | 解码丢帧 | 合计掉帧率 |
| --- | ---: | ---: | ---: | ---: |
| H.264 | 3,297 | 1 | 0 | 0.03033% |
| HEVC | 3,298 | 0 | 0 | 0% |

另完成 50 次真实播放器起停和 200 次导航。结束时旧 Player 和 Surface 都为 0，池中有一个复用过 49 次的 VideoLayer。

在同一台 120 Hz 机器上将显示回调请求设为 60 Hz，使用缓存位图，每页测 30 秒。这一组与上面含 JPEG 解码的 120 Hz 对照使用不同输入。长帧以实际回调到达间隔大于 25 ms 计。

| 页面 | 回调/秒 | P99（ms） | 最长间隔（ms） | 长帧数 / 样本数 |
| --- | ---: | ---: | ---: | ---: |
| 推荐 | 59.93 | 20.01 | 33.31 | 2 / 1,799 |
| 热门 | 60.00 | 19.31 | 30.12 | 1 / 1,801 |
| 搜索 | 59.93 | 19.26 | 30.96 | 3 / 1,799 |

三页都出现长帧，未达到每次都按时回调的目标。原始记录在 `.build/polish/final-standard/`，使用 `scripts/performance_check.py` 依次选择 `--only playback`、`--only stability` 和 `--only scroll` 复现。

### libmpv 同步对象和悬停回调

列表对照、第一轮 300 次起停和 4K60 测试仍使用旧 libmpv。随后在同一机器上分别采集 150 次起停，开启 `MallocStackLogging=1`，比较每个进程在第 25、150 次关闭时的两份完整堆快照。按类型汇总字节数，核对总和等于每份堆的原始总数。带栈采样会影响内存占用，以下数字只用于定位分配来源。

| 版本 | GLDFenceRec 数量 | gleCreateSyncObject 分配净增 | 堆中全部分配净增 | 闲置旧播放器数 |
| --- | ---: | ---: | ---: | ---: |
| 初轮测试包 | 761 → 2,881 | 2,120 个 | 3,950,188 B | 1 |
| 保持相同主程序，仅替换 libmpv | 60 → 64 | 0 个 | 3,070,320 B | 0 |
| 同时收窄悬停回调捕获范围 | 60 → 64 | 0 个 | 2,203,504 B | 0 |

- 同步对象的创建栈经过 `VideoLayer.draw`、`bili_mpv_render`、`ra_gl_ctx_submit_frame` 和 `glFenceSync`。在 [mpv 0.41.0 的嵌入式 OpenGL 路径](https://github.com/mpv-player/mpv/blob/v0.41.0/video/out/opengl/libmpv_gl.c#L42-L49)中，宿主控制交换缓冲，未提供 mpv 自有的交换回调。原版仍将同步对象加入等待队列，[消费该队列的代码](https://github.com/mpv-player/mpv/blob/v0.41.0/video/out/opengl/context.c#L267-L298)无法运行。移植 [上游修复 f74adc4](https://github.com/mpv-player/mpv/commit/f74adc4243bd9e1a8ee96d187c939e6232510650) 后，只有具备该回调的路径会建立这类同步对象。未禁止其他 GPU 同步，未强制清空引擎池。
- 初轮带栈测量中另一个 `PlayerModel` 的引用路径经过 SwiftUI 悬停处理器。闭包分配栈指向 `VideoDetailPage.detailInformation` 的 UP 主按钮。该处与直播头像现在只捕获高亮状态的 Binding，控制条回调只弱引用可见性控制对象。仅换库的一轮也没有残留旧播放器，无法把对象数差异单独归功于悬停修复。
- 三次带栈测量都没有复现初轮不带栈的 4 × 80 字节报告，不能凭分配大小推断它们的类型。其余净增长包括 FFmpeg、系统图形与 AppKit 分配。三轮均新增 3,125 个 `NSKeyValueDependency` 和 500 个 `__NSObserver`。在仅换库的一轮抽查 18 个新观察者，创建栈都经过 SwiftUI 文本框的 `AppKitTextInputSuggestionsBridge`。快照记录了存活分配，不足以证明所有分配都会持续累积。
- 对应本机目录为 `.build/polish/memory-stack/`、`stack-fence-only/`、`stack-final/`。每次运行 `python3 scripts/memory_check.py --app "$APP" --iterations 150 --stack-graphs --output "$OUT"`，输出目录须独立。堆快照只留本机。

### libmpv 修复后的起停、导航与回收

加入同步对象修复后的 Release 主程序 SHA-256 前缀为 `614246144274b5f1`，包内 libmpv 为 `ac725ac5fc6dc0d1`。用测试标识重签副本 `fence.app`，其主程序 UUID 与 Release 相同。下列结果包括上游补丁和悬停修复。构建时确认了原有的 43 个其他动态库和 FFmpeg 输入哈希未变，并检查了全部 46 个 Mach-O 的 arm64 架构、打包后哈希、依赖和签名。

| 未开启分配栈的 300 次起停 | 第 25 次 | 第 275 次 | 第 300 次 | 闲置约 47 秒 | 闲置 95 秒 |
| --- | ---: | ---: | ---: | ---: | ---: |
| RSS（MiB） | 311.27 | 312.14 | 338.50 | 335.92 | 未采 |
| Physical footprint（MiB） | 425.8 | 349.1 | 340.3 | 305.2 | 110.5 |
| DefaultMalloc 活跃（MiB） | 52.8 | 54.1 | 53.2 | 51.6 | 39.5 |

- 全程 435.6 秒，复用 299 次。每个检查点旧 Player 均为 0。末轮 RSS 跳升时，DefaultMalloc 的驻留量从 161.9 增到 188.4 MiB，活跃分配量反而回落。不能据此宣称 RSS 已稳定。闲置约 47 秒时 `leaks` 报 6 个未标明来源的分配，共 480 字节。
- 另开分配栈复查了 300 次，用时 528.7 秒。闲置约 47 和 95 秒的 `leaks` 都报告 0。此时 footprint 从 383.8 降至 176.3 MiB。采集工具改变了分配环境，不能据此否定普通运行的报告。两轮数据分别在 `.build/polish/memory-final/` 与 `.build/polish/stack-extended/`。
- 旧库初测中可见窗口在加载途中暂停时，音视频时钟无漂移、弹幕未提交且已释放电源断言，但 1.5 秒内多渲染 1 帧，按既有条件记为失败。原提交和初轮包各交替复测两次均通过，未确定首次原因。现在 `--only navigation` 还会检查每一个阶段是否实际运行。新包连跑 5 轮，暂停浏览、返回、Live Text、初载、换流和手动暂停都通过，仍要求观察期间渲染和弹幕增量均为 0。另记录加载完成到开始观察前的帧数以定位偶发重绘。证据在 `ancillary/navigation.log`、`nav-pairs/` 和 `navigation-verified/`。
- 初轮包的高速滚动诊断中，测试窗口位于实际指针下。移动期间卡片浮起 0 次，滚动停止后指针命中的卡片浮起。此项只覆盖悬停，不模拟鼠标点击。

## 2026-12-27 截图优化前的集成构建

本地临时签名 Release 主程序 SHA-256 为 `c5df6e34ec1b4927a73ae7f1d07112eae08dbfa8b358b120edd47e1dce015096`，包内 libmpv 为 `ac725ac5fc6dc0d1f1423c65e0a8e710f234c571e5848e732ae41c4e56589287`。测试用独立标识重签副本 `polished2.app`，移除 URL 注册，主程序 UUID 保持 `9B06FCB5-ED77-3344-91E1-7266F707BAB6`，44 个动态库和 FFmpeg 与该次打包的应用逐文件相同。仅保留系统 PATH，用运行时加载记录确认满屏从包内载入 44 个库，FFmpeg 载入 19 个，没有从 Homebrew 加载。以下为 M1 Max 本机实测。

### 播放和切换

- 本地 H.264 和 HEVC 各 60 秒，3,840 × 2,160、60 fps，均为 VideoToolbox，高质量配置，弹幕关闭。预热到 5.017 秒后两者的预期帧数各为 3,299。显示、解码丢帧计数的增量均为 0。原先中间版本 H.264 的 1 帧丢帧仍按该轮记录。此次未连接外屏。
- 50 次播放器起停和 200 次切页全部完成。结束时没有旧播放器或视频表面，复用池内 1 个 VideoLayer，复用 49 次。
- 3 轮独立导航检查均通过，覆盖浏览时暂停、返回恢复、实况文本、初次加载、换流和加载途中手动暂停。手动暂停的 1.5 秒观察窗内，音频时钟冻结、画面和弹幕提交增量均为零，电源断言已释放。此前有一次多绘一帧的记录，未将它从结果中剔除。
- 网络恢复与额外读取的代价见 [网络实测](Network.md)，渲染、字幕和合成 HDR 样本见 [运行证据](Evidence.md)。本地原始记录在 `.build/polish/delivery-standard/`、`nav-delivery/` 和 `delivery2/runtime/`。

### 60 Hz 列表回调

同一台 120 Hz 屏幕，设置 60 Hz 回调，缓存位图，每页 600 项各 30 秒。三页均测到滚动位置确实改变并反向。共 5,398 个样本中有 5 个间隔超过 25 ms，仍会偶发长帧。

| 页面 | 回调/秒 | P99（ms） | 最长间隔（ms） | 超过 25 ms / 样本数 |
| --- | ---: | ---: | ---: | ---: |
| 推荐 | 59.93 | 17.48 | 29.22 | 3 / 1,798 |
| 热门 | 60.00 | 16.71 | 24.80 | 0 / 1,801 |
| 搜索 | 59.97 | 17.68 | 33.30 | 2 / 1,799 |

### 集成包的 300 次起停和闲置回收

再次使用同一份本地 H.264 4K60 样本。这次在普通分配环境下，分别于关闭后约 47 秒和 95 秒采集 `ps`、`vmmap`、`leaks`。没有开启分配栈，也没有强制清空复用池。总耗时 434.8 秒，复用 299 次。各采样点旧播放器均为零，回收前的一次闲置检查还有 1 个池内视频层。

| 检查点 | RSS（MiB） | Physical footprint（MiB） | DefaultMalloc 活跃（MiB） | 图形加速器驻留（MiB） |
| --- | ---: | ---: | ---: | ---: |
| 第 25 次 | 301.00 | 415.9 | 52.9 | 185.1 |
| 第 100 次 | 302.42 | 379.9 | 53.2 | 171.6 |
| 第 200 次 | 307.41 | 398.5 | 53.9 | 185.2 |
| 第 300 次 | 312.42 | 390.1 | 54.5 | 171.6 |
| 闲置约 47 秒 | 309.69 | 359.2 | 53.0 | 158.5 |
| 闲置 95 秒 | 294.94 | 149.3 | 41.0 | 1.80 |

第 25 至第 300 次之间 RSS 仍增加 11.42 MiB，活跃分配增加 1.6 MiB。第一次闲置采样中 `leaks` 报告了 5 个 80 字节分配，共 400 字节。第二次为 0。第一次报告与此前 320、480 字节的报告均保留，来源尚未定位。数字的变化表明应分别看待复用期、回收后和带栈测量。有限循环不能排除长期增长。本轮结果在 `.build/polish/memory-delivery/`。

### 集成包与原提交的 120 Hz 对照

本次重新对比 `aed233d` 的隔离程序和 `polished2.app`。仍使用 1,280 × 850 pt、2×、600 条数据、2,400 pt/s、JPEG 解码路径和每轮 18 秒采样。三页各交替 3 对，共 18 次，实际滚动均已核实，鼠标位置在窗口内的比例均为 100%。表中为各项三次测量的中位数，左侧为原提交，右侧为集成包。

| 页面 | 进程 CPU | 采样 RSS 峰值（MiB） | 显示回调/秒 | 回调间隔 P99（ms） | 主线程忙时 P99（ms） | 错失刷新比例 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 推荐 | 88.08 → 56.64% | 395.08 → 288.52 | 119.28 → 119.00 | 14.03 → 13.35 | 11.36 → 8.04 | 0.602 → 0.833% |
| 热门 | 86.72 → 56.18% | 402.02 → 288.34 | 119.55 → 119.78 | 13.94 → 12.03 | 9.39 → 7.99 | 0.370 → 0.185% |
| 搜索 | 68.70 → 48.67% | 371.25 → 296.91 | 119.83 → 119.89 | 8.38 → 8.58 | 7.63 → 7.17 | 0.139 → 0.092% |

进程 CPU 中位数相对下降 29.2%–35.7%，采样 RSS 峰值中位数相对下降 20.0%–28.3%。推荐页少了 0.28 次回调/秒，错失刷新比例增加 0.231 个百分点。热门的单次最长回调间隔由 22.60 增至 25.40 ms，搜索页 P99 增加了 0.19 ms。不同轮次有波动，不能把资源下降推论为所有页面的回调都更稳定。每轮报告在 `.build/polish/final-ab/`。

另外用 `--pointer hover` 让卡片正常响应悬停。第一次停稳时指针在窗口内、未命中卡片。随后在 2,400、2,405、2,410 pt/s 三个固定速度各测一次，三次均命中并在停稳后浮起。四次滚动期间浮起次数均为 0。没有移动系统指针或模拟系统点击。见 `.build/polish/media-delivery/`。

### 1080p30 进程 CPU 和能耗指标

使用同一份 65 秒 H.264/AAC 短片，接通电源，VideoToolbox、高质量配置、同一窗口和渲染尺寸。打开弹幕层，分别测空列表与间歇出现的 69 条弹幕。先测原提交、集成包，再反向测集成包、原提交，共 8 次播放。每次从预热 5 秒后开始，按 `ps` 的 CPU 时间增量计算进程 CPU，从 `top` 取得 28 个有效的能耗影响样本。该指标无瓦数单位。未提权，未使用 `powermetrics`。

| 内容 | 原提交两次 CPU | 集成包两次 CPU | 原提交两次能耗影响均值 | 集成包两次能耗影响均值 |
| --- | --- | --- | --- | --- |
| 无弹幕 | 16.01%、8.95% | 7.63%、14.92% | 16.04、8.66 | 7.34、15.03 |
| 间歇弹幕 | 26.50%、27.31% | 23.69%、26.38% | 26.62、27.46 | 23.78、26.49 |

无弹幕的差异方向在反转顺序后也反转，不能据此声称整机功耗降低。间歇弹幕两次的 CPU 均略低，弹幕提交约 102 次/秒。集成包首次无弹幕测试在预热后显示丢 1 帧，约 0.0556%。其余 7 次没有显示丢帧，8 次都没有解码丢帧。各轮数值和 WindowServer 参考值在 `.build/polish/power-comparison/`，可用 `scripts/performance_check.py --only power --power-rounds 1` 依次指定两个程序和不同的 `--power-label` 复测。

## 2026-12-27 截图与播放连续性

播放测试最初只检查图片尺寸、结束前的播放进度和解码器状态。检查逐秒数据时发现，即使最终生成了 PNG，4K60 视频在截取画面的那一秒也只绘制了 42 帧。为此又测了同一时段不截图的对照组。

### 单次截图

用 M1 Max 内屏、VideoToolbox 和本地 HEVC 4K60 合成短片，开启密集弹幕。隔离 Debug 窗口模拟沉浸布局，渲染目标 4,112 × 2,314，输出 3,840 × 2,160 的 PNG。每轮运行 31 秒，按“不截图、截图、截图、不截图”的顺序运行。第 21.3 秒请求截图，以最接近第 20、24 秒两次采样的 mpv 计数之差衡量影响。表中的 0 只适用于这 4 秒。

| 显示丢帧增量 | 不截图 1 | 截图 1 | 截图 2 | 不截图 2 |
| --- | ---: | ---: | ---: | ---: |
| 优化前 | 0 | 17 | 17 | 1 |
| 跟随显示帧截图 | 0 | 0 | 0 | 0 |
| 补齐单帧和低帧率处理后 | 0 | 0 | 0 | 0 |

最后两次截图所在秒，渲染帧数均增加 60。最后四轮从开始至结束分别记录 1、2、3、2 帧显示丢帧。对照数据分别在 `.build/polish/capture-before/`、`capture-optimized/` 和 `capture-post/`。

旧路径在渲染锁内分配并初始化整幅像素数组，另行调用 mpv 绘制，还可能提前取走待显示的帧。采样不足以将 17 帧精确分摊给各原因。现在普通播放跟随真实绘制，在向 mpv 报告交换前按原尺寸读回。平滑播放只在合法的显示同步时机取当前绘制目标。一次回读只分配一块像素存储，相同尺寸的同帧请求共享结果。构图、EDR 转换和压缩都不占用渲染锁。播放器切换、纯音频、窗口隐藏或跳转会取消未完成的旧请求，2 秒超时可避免无限等待。

### 不再更新的画面与跳转

第一版优化在只有一张封面的 60 秒音轨和每 4 秒才更新一帧的视频中都超时。后一段视频前 20 秒红色，其后蓝色。第 13.30 秒请求截图、13.52 秒跳转至媒体第 24 秒，第一版错误保存了蓝色。新路径等待 80 ms 后，在普通播放没有排队帧和待报告交换时，先读回原尺寸画面，紧接着照常绘制屏幕。读回和屏幕绘制之间若有新帧到达，仍由屏幕绘制完成呈现。

修复后，320 × 180 封面和 640 × 360 的两张低帧率截图均成功。跳转前保存的是红图，随后播放器进度到达第 24 秒。三张 PNG 解码成 RGB24 后逐字节与旧版一致，三轮均无显示或解码丢帧。最早的短跑在场景记录落盘前结束，故以每轮 22 秒、同时有播放报告和场景记录的配对结果为准。详见 `capture-edge-complete/` 和 `capture-edge-ready/`。

### 连拍和平滑播放

下表每格为一个 28 秒进程中第 20 至 24 秒的显示丢帧增量。固定画面使用 1,800 个相同的 4K HEVC 帧，分别检查不同布局和播放模式的新旧输出，避免用两个不同时刻的视频画面判断颜色差异。动态画面使用前述 4K60 合成短片。连拍请求时刻为第 21.30、21.35、21.50、21.80 秒。

| 测试条件 | 优化前 | 补齐低帧率处理后 |
| --- | ---: | ---: |
| 固定画面，沉浸布局 | 17 | 0 |
| 固定画面，3,500 × 1,968 渲染目标 | 16 | 0 |
| 固定画面，暂停 | 0 | 0 |
| 固定画面，平滑播放 | 4 | 0 |
| 动态画面，不加密集弹幕 | 17 | 0 |
| 动态画面，连续四次 | 40 | 0 |
| 动态画面，暂停 | 0 | 0 |
| 动态画面，平滑播放 | 5 | 0 |

两版的四次连拍都报告四次成功写入。诊断入口写同一个 PNG，验证了四次保存成功和最终文件，未将它算成四个独立图像样本。四组固定画面分别解码至 RGB24，每组新旧完整像素的 SHA-256 一致。窗口比源视频小时，普通截图仍导出原生 3,840 × 2,160。两轮较早的固定画面对照也分别给出相同的像素哈希，原版小窗口丢帧在 16–17 之间，平滑播放在 3–4 之间。原始记录在 `capture-reference/`、`capture-reference-repeat/`、`capture-old-check/` 和 `capture-stable/`。

截图之外仍有波动。补齐低帧率处理后，两次平滑播放的整段计数为 15 和 12 帧，主要集中在进入沉浸布局附近。两次暂停试验在恢复时所在秒分别掉了 5 和 4 帧。下面单独测试恢复播放，不把它们归因于截图。

### HDR、竖屏和取消

用 640 × 360 和 3,840 × 2,160 的 HEVC Main10 PQ 色条及 720 × 1,280 的 H.264 BT.709 竖屏样本，分别在播放和暂停时截图。两种 PQ 样本均实际进入 EDR 路径，竖屏使用 SDR。每组新旧 PNG 的尺寸一致，解码至 RGB24 的完整像素哈希也逐组一致。4K PQ 在第 18.5 秒截图，从第 18 至 20 秒的显示丢帧增量由 13 降为 0，另五组均为 0。这里只验证了八位 sRGB 文件，未验证物理面板的 HDR 效果。详见 `capture-hdr-previous*`、`capture-hdr-fresh*` 和 `capture-portrait-*`。

再用低帧率素材把截图到跳转的时间差缩到 20 ms。旧请求在读取前取消，磁盘没有生成文件。另一次在跳转后重新截取，只有新请求写出 640 × 360 的蓝色图片。20 ms 内改为纯音频也会取消旧请求，切回视频后重新使用 VideoToolbox。见 `capture-edge-race/`。这些验证走的是播放器和图片编码器，未操作系统保存面板、剪贴板或默认看图应用。

<details>
<summary>在本地重放 4K60 单次截图和连拍</summary>

复测只需新编译的隔离 Debug 包与本地合成媒体。下列命令每次新建目录，应用只写自己的报告和视频帧，不截桌面。对照轮移除 `21.3:capture-frame,`，连拍轮在同一位置改为 `21.3:capture-frame,21.35:capture-frame,21.5:capture-frame,21.8:capture-frame,`。连拍的报告以同一文件名落盘，应再核对日志中已完成写入的次数。

```sh
set -e
out=$(mktemp -d "$PWD/.build/playback-capture.XXXXXX")
touch "$out/go"
actions='7.4:danmaku-sample,12.5:stage-fullscreen,21.3:capture-frame,24.5:danmaku-sample'
MANPING_DEMO_SCENE=hero MANPING_DEMO_OUT="$out" \
  MANPING_DEMO_ASSETS="$PWD/docs/media/.assets" \
  MANPING_DEMO_MEDIA="$PWD/.build/perf-media/testsrc2-hevc-4k60.mp4" \
  ".build/ui/满屏 Debug.app/Contents/MacOS/Manping" \
  --ui-quiet --skip-auth --ui-fixture --ui-playback-report "$out/play.json" \
  --ui-report-seconds 31 \
  --ui-report-actions "$actions" \
  >"$out/run.log" 2>&1
python3 - "$out" "$actions" <<'PY'
import json, pathlib, struct, sys
root = pathlib.Path(sys.argv[1])
samples = json.loads((root / "play.json").read_text())["samples"]
assert len(samples) >= 30 and not json.loads((root / "events.json").read_text())["notes"]
assert all(s["preferences"] == "memory" and not s["error"] for s in samples)
def near(t):
    sample = min(samples, key=lambda s: abs(s["t"] - t))
    assert abs(sample["t"] - t) < 0.25 and sample["hwdec"] == "videotoolbox"
    assert sample["screen"]["immersive"] and not sample["paused"]
    return sample
a, b = near(20), near(24)
assert b["time"] - a["time"] > 3.6
saved = (root / "run.log").read_text().count("Playback frame capture ready:")
image = root / "play.png"
assert saved == sys.argv[2].count("capture-frame") and image.is_file() == bool(saved)
if image.is_file():
    assert struct.unpack(">II", image.read_bytes()[16:24]) == (3840, 2160)
print("VO", b["drops"] - a["drops"], "decode", b["decoderDrops"] - a["decoderDrops"],
      "captures", saved, "file", image.is_file())
PY
```

</details>

### 暂停后继续播放

暂停时停止显示刷新，原先恢复时要等下一次 100 ms 状态检查才会重新启动显示链路。现在内置 mpv 成功执行继续播放命令后，先在命令队列确认有有效视频、没有正在加载、未暂停且未等待缓存，再通知主线程。主线程核对播放器、视频、渲染表面和最近一次播放意图，丢弃被后续暂停、停止、关闭、切到纯音频或换片取代的恢复。防休眠和实况文本仍由原有引擎状态驱动。

比较使用已完成截图修复的两个隔离 Debug 包，唯一的播放器改动是上面的恢复逻辑。4K60 为 HEVC，1080p30 为 H.264。每进程 58 秒、每次 4 秒，共 10 次暂停和继续，故意改变每次继续的触发时刻。第 16 至 56 秒不截图、不跳转、不改变窗口。先跑旧版、新版，再倒转素材顺序跑新版、旧版。单元格是对应进程在这 40 秒间的累计显示丢帧。

| 本地素材 | 旧版第 1 轮 | 新版第 1 轮 | 新版第 2 轮 | 旧版第 2 轮 | 各 20 次合计，旧 → 新 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4K60 普通 | 35 | 9 | 7 | 42 | 77 → 16 |
| 4K60 平滑 | 58 | 25 | 28 | 55 | 113 → 53 |
| 1080p30 普通 | 2 | 1 | 4 | 5 | 7 → 5 |

12 个进程的测量区间内解码丢帧均为 0。4K60 普通模式有掉帧的周期从 19/20 降至 10/20。平滑播放仍然每次都有显示丢帧，单次最多从 11 帧降为 4 帧。1080p30 差异小。计数包含暂停和继续两个动作，报告每秒采样，无法直接换算成按键到画面的精确毫秒数。原始报告依次在 `.build/polish/resume-first/`、`resume-updated/`、`resume-reversed/` 和 `resume-baseline/`。

<details>
<summary>重放暂停和继续的 10 个周期</summary>

重放时仍使用前述隔离 Debug 包和本地视频。将 `--ui-report-seconds` 改为 58，并用下列命令替换 `actions` 的赋值。仅在平滑播放组加上第 9.5 秒的开关。每次运行使用新目录，脚本不执行截图。检查 `play.json` 中第 16 至 56 秒每个周期里的暂停状态、实际媒体进度、画面提交和丢帧计数。具体取样时刻和判据如下。

```sh
actions=$(python3 - <<'PY'
items = ["7.4:danmaku-sample", "12.5:stage-fullscreen"]
# items.append("9.5:smooth-motion=1")
for i in range(10):
    start = 16 + i * 4
    items.extend([f"{start + .32:.2f}:pause", f"{start + 1.40 + .01 * ((7*i)%10):.2f}:pause"])
print(",".join(items))
PY
)
```

用下面的检查替换上面 PNG 测试后的 Python 代码。对齐每秒报告，避免把相邻两次恢复的丢帧算到同一个周期。每周期开始时在播放，下一次报告已暂停，再下一次报告已恢复，后段媒体时间和渲染帧数都应继续增加。

```sh
python3 - "$out" <<'PY'
import json, pathlib, re, sys
root = pathlib.Path(sys.argv[1])
samples = json.loads((root / "play.json").read_text())["samples"]
assert len(samples) >= 57 and not json.loads((root / "events.json").read_text())["notes"]
assert all(r["preferences"] == "memory" and not r["error"] for r in samples)
def at(t):
    s = min(samples, key=lambda r: abs(r["t"] - t))
    assert abs(s["t"] - t) < 0.21 and s["hwdec"] == "videotoolbox" and s["screen"]["immersive"]
    assert s["dmRender"]["frameGPUFailures"] == 0
    return s
def frames(s):
    return int(re.search(r"frames=(\d+)", s["render"])[1])
drops = []
for t in range(16, 56, 4):
    start, hold, play, a, b = [at(t + i) for i in range(5)]
    assert hold["paused"] and not any(s["paused"] or s["buffering"] for s in (start, play, a, b))
    assert .8 < (b["time"] - a["time"]) / (b["t"] - a["t"]) < 1.25 and frames(b) > frames(a)
    assert b["decoderDrops"] == start["decoderDrops"]
    drops.append(b["drops"] - start["drops"])
print("VO", drops, "total", sum(drops))
PY
```

</details>

### 快速连续点按

用上述三种配置验证更短的操作间隔。第 14.32 秒首次暂停，随后每 3 秒安排一组“继续、暂停”，共 7 组，第 37.44 秒最后一次继续。在每组触发前以及之后约 1、2 秒分别检查状态。要求暂停期间的媒体时间差小于等于 20 ms，绘制帧数和弹幕提交没有新增，最后继续时第 40 至 42 秒的媒体进度至少增加 1.7 秒。

4K60 普通模式在原路径的第 7 组和提前恢复显示后的第 2 组都出现过状态反转，最后一次继续变成了暂停。平滑模式和 1080p30 在同一脚本下没有复现。出错期间每秒媒体时间、画面和弹幕仍在增加。初次排查只有逐秒报告，不能直接确认每个回调的先后顺序。确定性测试另行构造了旧的引擎样本在两次操作之间到达的情况。

现在内置引擎对已排队的暂停或继续命令记录序号。命令得到确认前，旧采样仍可上报计数，但不能改动暂停状态、识别层、显示刷新或防休眠。过期确认不能解开更新的保护。快速继续后再次暂停时，允许实况文本在下一次有效暂停确认后重新识别。隔离 Debug 报告的 `pauseActions` 只记录各次触发的相对时间和切换前后状态。

| 计划间隔 | 三种配置实测间隔 | 触发次数 | 停稳区间通过 | 第 40 至 42 秒媒体进度 |
| --- | ---: | ---: | ---: | ---: |
| 25 / 55 ms | 23.38–59.55 ms | 48 | 21 / 21 | 各 2.00 秒 |
| 9 / 34 ms，改变起点和顺序 | 8.63–42.47 ms | 48 | 21 / 21 | 各 2.00 秒 |

96 次触发的前后状态都符合预期。42 个停稳区间内媒体进度漂移、视频绘制增量和弹幕提交增量的最大值均为 0。测试使用与播放按钮相同的 `togglePause()`，未注入物理键盘或鼠标事件。两次原失败在 `resume-rapid-stock/regular/` 和 `resume-rapid-updated/regular/`，修复后记录在 `resume-confirm-rapid/` 和 `resume-confirm-shift/`。

### 暂停时已排队的最后一帧

给暂停命令增加确认保护后，重新测了两轮。固定节奏下，三种配置各 20 次暂停和继续，显示丢帧合计依次为 19、56、20 帧。1080p30 的 20 帧均记录在暂停附近。将每个 4 秒周期里的暂停偏移改为 `0.16 + 0.047 × ((7 × i) % 11)` 秒，继续时刻保持不变。按旧、新、新、旧的顺序，上述 1080p30 测试变为 8、6、3、9 帧，合计 17 → 9。固定周期会受渲染和检查时机影响，两种测法都保留。

暂停会停止显示刷新。mpv 0.41.0 的 `vo_libmpv.c` 在 `flip_page` 中最多等待 200 ms，届时还没有消费的待显示帧会计作丢帧。播放器原有的备用检查间隔是 250 ms。仅凭逐秒采样无法证明每次丢帧都来自该超时。

现在普通播放首次确认用户暂停时，原视频窗口若仍可见，会给已经排队的帧一次正常绘制机会。对引擎、视图状态和请求序号再次检查后，只有存在 `PRESENT` 且没有 `BLOCK_VSYNC` 的画面才会绘制。浏览引起的暂停、平滑播放、初始暂停、切换媒体和已恢复播放的请求都不适用。定时器频率没有变化，也不会为不存在的画面报告交换。

再用交错时刻，只对比有无此次补画。1080p30 顺序为未补画、补画、补画、未补画，每组 10 个周期，分别掉 3、0、0、1 帧。新增路径两组都没有显示或解码丢帧。原始报告在 `resume-repeat-final/`、`resume-repeat-final-b/`、`resume-stagger/` 和 `resume-frame-stagger/`。

### 暂停和继续的最终交叉复测

以已优化截图、尚未改变暂停和继续行为的 Debug 包为对照，测量提前恢复显示、命令确认保护和暂停尾帧处理的合并效果。除本节描述的播放控制逻辑与诊断记录外，沿用同一版本的 libmpv、合成素材和画面配置。回到每 4 秒第 0.32 秒暂停的固定节奏。每个进程有 10 个周期，表中为第 16 至 56 秒的显示丢帧总数，包含操作后继续播放时的丢帧。

| 本地素材 | 优化前 1 | 优化后 1 | 优化后 2 | 优化前 2 | 20 个周期，前 → 后 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4K60 普通 | 34 | 8 | 12 | 34 | 68 → 20 |
| 4K60 平滑 | 56 | 28 | 29 | 75 | 131 → 57 |
| 1080p30 普通 | 8 | 1 | 1 | 6 | 14 → 2 |

12 个进程在测量区间都没有解码丢帧。单个 4 秒周期内最多的显示丢帧数，4K60 普通从 8 降为 2，平滑从 21 降为 5，1080p30 从 6 降为 1。4K60 平滑旧版第二轮有一个周期掉了 21 帧，这一轮已完整计入，不能把整轮波动都归因于同一个原因。新版本平滑模式每个周期仍有显示丢帧。日志按运行顺序在 `resume-frame-before/`、`resume-frame/`、`resume-frame-b/` 和 `resume-frame-after/`。

补画改动后再次运行相同的六组快速切换。两种计划间隔对应的实际间隔为 23.18–54.61 ms 和 21.26–42.30 ms。96 次触发均符合预期，42 段停稳期内进度、渲染帧数和弹幕增量均为 0，最后两秒媒体进度增加 2.000–2.033 秒。首轮验证的 8.63 ms 是较早构建上的实测最短间隔，未在本轮达到。报告在 `resume-frame-rapid/` 和 `resume-frame-shift/`。

## 2026-12-27 本地测试包

本轮在 M1 Max、64 GiB、内屏 120 Hz、macOS 27.2.1 上串行复测。基线是 `opensource-prep` 的 `aed233d`，更改保留在工作区。测试包沿用工程中的版本号，未创建新发行版、替换已安装应用或写入发行目录。本节的结果属于第一轮整包验收使用的 `delivery5`。随后还修正了加载期暂停状态与最低系统版本，见下一节。

| 构建 | 标识与校验 |
| --- | --- |
| 临时签名的 Release | `.build/polish/delivery5/满屏.app`，主程序 SHA-256 为 `fdd9723f257bc2c513a627b6c643c732f63e12aab4566ff1c6f99c703da5b69a` |
| 隔离测试副本 | `polished5.app`，移除 URL 注册，主程序 SHA-256 为 `49a6a26d03b076c9f2e618c315c304ebafb88c594aa2817cf6d93741c985adea` |
| 两者共同的主程序 UUID | `EAD22FBC-91F3-379E-8D1D-B7648B757F77`，28 个 `__TEXT` 区段逐一相同 |
| libmpv | SHA-256 为 `ac725ac5fc6dc0d1f1423c65e0a8e710f234c571e5848e732ae41c4e56589287`，与 Debug 中使用的库相同 |

包内 46 个 Mach-O 文件均为 arm64，逐项验证签名、哈希、依赖和 RPATH。在仅包含系统路径的 PATH 下，隔离副本启动后加载 44 个随附库，FFmpeg 加载 19 个，均未从 Homebrew 加载。播放器在媒体隔离检测中确认 VideoToolbox 工作，媒体时间推进至 3.767 秒。证据在 `delivery5/static.log`、`checks/delivery5-signature.log` 和 `checks/delivery5-runtime.log`。本地临时签名没有 Apple 公证。

### 操作与截图复验

视频层的定时器、显示链路、暂停和截图回调共用一个在初始化时绑定的弱引用，移除了对整个 `CAOpenGLLayer` 子类的 `@unchecked Sendable` 声明。Release 构建中该文件原有的 6 项并发诊断已消失。OpenGL 和 CVDisplayLink 的弃用警告仍在。隔离 Debug 包使用新模板，以与按钮相同的播放器入口和本地时序动作复测。

- 45 秒控制测试中，暂停、继续、纯音频、恢复视频、跳转、截图、倍速和沉浸布局均通过。纯音频三个样本的渲染计数保持在 296，媒体进度约为 1.003 倍，1.5 倍速段实测 1.50 倍。输出 PNG 为 1,920 × 1,080。包含启动和切换，全段显示丢帧 3 帧。
- 41 秒 4K60 HEVC 测试中，保持密集弹幕。第 20 至 24 秒原先只绘制 222 帧，最终为 240 帧。截图所在秒由 42 恢复到 60 帧，PNG 为 3,840 × 2,160。整个进程显示丢帧 2 帧，稳定区间没有新增。
- 两轮均未记录卡顿、解码丢帧或弹幕 GPU 错误。这两组由 Debug 诊断入口触发，未自动点击桌面。原始报告在 `playback-picture/`，截图修复前同一套动作在 `playback-verified/`。

最终 Debug 再次完成 4 轮交叉对照和 8 轮 4K 截图场景。单次、连续四次和平滑播放截图的 4 秒窗口，显示丢帧增量均为 0，四次写入都有独立成功记录。13 组固定样本完整像素与改动前逐组一致，包括 4 组 4K SDR、4 组 PQ、2 组竖屏以及封面、每 4 秒一帧和截取后跳转 3 组。另测了跳转与纯音频在 20 ms 内取消旧请求。证据在 `capture-production-debug/`、`capture-shipping/`、`capture-hdr-shipping*`、`capture-portrait-shipping/` 和 `capture-edge-shipping*`。

两套快速点按脚本在这个构建上共记录 96 次触发，实测同组两次动作的最短间隔为 19.47 ms。42 段暂停停稳期的进度差、额外视频绘制和弹幕提交仍为 0。最后继续播放的两秒，媒体时间推进 1.983–2.000 秒。见 `ship-rapid/` 和 `ship-shift/`。

另按固定节奏，在最终构建上正向、反向各测 3 种配置。这次没有再穿插旧版本。4K60 普通分别掉 5、7 帧，平滑分别掉 32、26 帧，1080p30 两轮都是 0 帧，全部 6 轮解码丢帧均为 0。因为测量顺序不同，前文交叉对照表保留原始配对结果。原始报告在 `ship-pause/` 和 `ship-pause-b/`。

### Release 播放、切换与 60 Hz 列表

本地 H.264、HEVC 两段合成媒体均为 3,840 × 2,160、60 fps，每段 60 秒，VideoToolbox、高质量配置，关闭弹幕。渲染目标为 1,744 × 982，不能把 4K 源解码当作原生 4K 全屏输出。按各自预热完成时的计数计算增量。

| 编码 | 预热至 | 预期帧数 | 绘制增量 | 显示丢帧 | 解码丢帧 |
| --- | ---: | ---: | ---: | ---: | ---: |
| H.264 | 5.033 s | 3,298 | 3,298 | 0 | 0 |
| HEVC | 5.017 s | 3,299 | 3,299 | 0 | 0 |

50 次播放器起停及 200 次切页后，旧播放器和表面计数都是 0，复用池保留一个 VideoLayer，复用 49 次。独立导航检查连续 3 轮通过，覆盖暂停浏览、返回、实况文本、初载、换流和加载途中手动暂停。实况文本三轮都得到并清除了识别结果。手动暂停后 1.5 秒的观察期内，音频时钟冻结、渲染和弹幕增量为 0，系统防休眠断言已释放。记录见 `picture-standard/` 和 `nav-picture/`。

在 120 Hz 内屏上请求 60 Hz 回调，缓存位图，每页 600 项、30 秒，实际滚动位移和反向均已验证。共有 8 / 5,398 次回调间隔超过 25 ms。统计的是显示回调，并非每一帧都由屏幕面板实际显示的证明。

| 页 | 回调/秒 | P99（ms） | 最长间隔（ms） | 超过 25 ms / 样本数 |
| --- | ---: | ---: | ---: | ---: |
| 推荐 | 59.97 | 19.676 | 36.301 | 1 / 1,800 |
| 热门 | 59.94 | 20.441 | 29.683 | 4 / 1,799 |
| 搜索 | 59.94 | 19.511 | 30.564 | 3 / 1,799 |

### 最终包的 300 次起停

使用同一段 H.264 4K60 视频，每次确认时钟和绘制在推进后才关闭，运行约 434.6 秒。默认池复用 299 次，14 个生命周期检查点均无旧播放器。最后一次刚关闭时仍有一个表面，第一次闲置采样时已经释放。此时 300 个历史层引用对应同一复用层。未强制清理缓存。

| 取样点 | RSS（MiB） | Physical footprint（MiB） | DefaultMalloc 活跃（MiB） | IOSurface 驻留（MiB） | IOAccelerator graphics 驻留（MiB） |
| --- | ---: | ---: | ---: | ---: | ---: |
| 25 次 | 304.41 | 416.3 | 53.0 | 18.1 | 181.9 |
| 100 次 | 305.83 | 392.4 | 53.3 | 18.1 | 185.1 |
| 200 次 | 314.61 | 387.5 | 54.1 | 18.1 | 171.5 |
| 300 次 | 315.02 | 375.0 | 54.7 | 18.1 | 190.2 |
| 闲置约 47 秒 | 312.19 | 339.2 | 53.3 | 18.1 | 172.0 |
| 闲置 95 秒 | 299.47 | 126.4 | 41.1 | 4.89 | 1.8 |

第 25 到第 300 次 RSS 增加 10.61 MiB，活跃分配增加 1.7 MiB。95 秒时的 footprint 比刚关闭低 248.6 MiB。三种内存口径不能相加。两次 `leaks` 检查分别报告 5 × 80 字节和 0 字节，初次报告未给出可定位的对象类型。保留这次 400 字节报告，单次归零不足以证明所有使用场景都没有泄漏。原始记录见 `.build/polish/memory-picture/`。

### 鼠标悬停和媒体隔离

最新 Release 在 120 Hz 下用 `--pointer hover` 运行四次。2,400 pt/s 两次停稳后鼠标都不在卡片上，卡片未浮起。2,405 与 2,410 pt/s 两次均命中并浮起。四轮滚动中卡片浮起次数均为 0。另通过本地媒体隔离运行检查。记录见 `media-picture/`。

### 最终包与原提交的 120 Hz 对照

比较 `aed233d` 和 `polished5.app`。两者均以独立测试标识运行，1,280 × 850 pt，2×，每页 600 项。按 2,400 pt/s 滚动，2 秒预热后记录 18 秒。8 个 JPEG 样本对应 600 个独立图片键，经生产解码和缓存路径显示。每页新旧交替运行三对，共 18 次，均观察到实际滚动和反向，指针在窗口内的比例为 100%。下表由各次原始记录重新计算中位数并与汇总文件核对，单核满载对应 100% CPU。

| 页面 | 进程 CPU | RSS 峰值（MiB） | 回调/秒 | 间隔 P99（ms） | 主线程忙时 P99（ms） | 错失刷新比例 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 推荐 | 89.43 → 56.86% | 399.34 → 288.34 | 119.28 → 118.84 | 14.154 → 13.893 | 12.607 → 7.982 | 0.602 → 0.972% |
| 热门 | 89.93 → 57.07% | 403.36 → 289.17 | 119.34 → 118.70 | 14.247 → 14.104 | 12.311 → 8.068 | 0.555 → 1.111% |
| 搜索 | 74.12 → 50.84% | 370.88 → 296.72 | 119.89 → 119.89 | 8.664 → 8.492 | 8.256 → 7.462 | 0.092 → 0.092% |

各页 CPU 中位数相对降低 36.4%、36.5%、31.4%，采样 RSS 峰值相对降低 27.8%、28.3%、20.0%。三页主线程忙时 P99 均下降。推荐和热门平均每秒的回调次数中位数分别减少 0.44 和 0.64，按时间戳计算的错失刷新比例分别增加 0.370 和 0.556 个百分点。搜索页回调频率持平。新版本推荐和搜索各有一轮出现间隔超过 25 ms 的回调，未达到完全无长帧。原始日志和每轮数据见 `.build/polish/picture-ab/`。

### 最终包的 1080p30 能耗抽查

接通电源、VideoToolbox、高质量配置，沿用上文 H.264 素材和 1,744 × 982 渲染目标。预热后各观察 60 秒。空弹幕时进程 CPU 为 15.73%，`top` 的进程能耗影响均值 15.72。间歇显示 69 条弹幕时分别为 27.72% 和 27.86，弹幕平均每秒呈现 102.65 帧。两轮各有 28 个能耗样本，显示和解码均无新增丢帧。前文多轮有明显顺序波动，这一轮也不能说明整机功耗和电池续航。日志见 `picture-power/`。

### 本地 4K60 连续播放一小时

接通电源，使用同一个隔离 Release 包，窗口为 1,280 × 850 pt。把 60 秒的合成 HEVC 视频按原码流重复封装 60 次，加入 48 kHz 双声道静音 AAC。用 `ffprobe` 核对为 3,840 × 2,160、60 fps、216,000 帧，两条轨道均为 3,600 秒。播放时不需要跳转或重新打开媒体。启用间歇弹幕，每 20 秒里前 10 秒每秒约两条。选用 VideoToolbox 和高质量配置，实际画面目标为 1,744 × 982 像素。

- 媒体时间从预热结束的 5.067 秒到 3,600.000 秒，按时间推算 215,696 帧，记录到 215,693 次渲染。显示丢帧 1，解码丢帧 0，总掉帧率 0.000464%，低于原定的 0.1%。预热时两种丢帧计数均为 0。渲染次数记录 C 接口成功调用，包含重绘。媒体时间、渲染次数和 mpv 丢帧计数取样不同步，不能用前两者相减推算丢帧。
- 共装入 3,599 条合成弹幕。预热后 3,595.007 秒内弹幕层确认呈现 374,909 次，平均 104.29 次/秒。GPU 失败、等待在途命令而跳过与渲染跳过均为 0。另有 2,545 次呈现回调没有给出正的 `presentedTime`。这项统计属于独立的弹幕层，未计作视频丢帧。
- 用 `ps` 取得 6,967 组应用进程样本。按单调时钟分段，排除启动后的前 10 秒和满 3,600 秒后的收尾，共采用 6,944 组，采样间隔中位数 0.517 秒，最长 0.528 秒。CPU 是各次进程采样均值，单核满载为 100%。RSS 取中位数和采样峰值。

| 分钟 | 样本 | CPU 均值 | RSS 中位数（MiB） | RSS 峰值（MiB） |
| --- | ---: | ---: | ---: | ---: |
| 0–10 | 1,142 | 34.48% | 331.62 | 332.48 |
| 10–20 | 1,161 | 37.23% | 333.38 | 334.19 |
| 20–30 | 1,160 | 38.93% | 335.19 | 336.06 |
| 30–40 | 1,161 | 36.96% | 337.22 | 337.94 |
| 40–50 | 1,160 | 39.23% | 338.12 | 338.61 |
| 50–60 | 1,160 | 38.94% | 338.33 | 339.23 |

弹幕提交与实际呈现的回调可以跨过预热分界，两个时间窗口的计数不一定相等。包含预热的完整记录中，378,031 次提交对应 375,476 次确认呈现和 2,555 次未确认呈现，后者约占 0.68%。无弹幕时会降低刷新频率并跳过重复的清屏操作，不能按全程 120 Hz 计算缺失的弹幕帧。

全段纳入统计的样本 CPU 均值为 37.64%，RSS 采样峰值为 339.23 MiB。最后 10 分钟相对首段的 RSS 中位数增加 6.71 MiB。另计收尾样本时峰值为 340.20 MiB。这是单轮播放的进程取样，无法据此估算电池续航或判断内存是否泄漏。没有覆盖真实直播、外接物理显示、睡眠恢复、整夜播放或主观听感。

原始记录见本机 `.build/polish/playback-hour/`，包括输入信息、播放器日志、CSV 和 `summary.json`。运行后已移除约 11.34 GB 的临时长视频。复测时将 `APP` 设为隔离包路径，`OUT` 设为至少有 12 GB 可用空间的新目录。下面的复测命令会保留长视频供检查。短片由 `scripts/performance_check.py` 生成。

```sh
set -e
mkdir -p "$OUT"
BIN="$APP/Contents/MacOS"
"$BIN/ffmpeg" -n -nostdin -v error -stream_loop 59 -i .build/perf-media/testsrc2-hevc-4k60.mp4 \
  -f lavfi -i anullsrc=r=48000:cl=stereo -t 3600 -map 0:v:0 -map 1:a:0 \
  -c:v copy -tag:v hvc1 -c:a aac -b:a 80k "$OUT/one-hour.mp4"
PYTHONPATH=scripts python3 -B - "$BIN/Manping" "$OUT" <<'PY'
from pathlib import Path
from performance_check import run_app
import sys

binary, output = [Path(arg).resolve() for arg in sys.argv[1:]]
run_app(binary, ["--perf-play-local", str(output / "one-hour.mp4"),
    "--perf-source-fps", "60", "--perf-danmaku", "bursty"], "continuous-hevc60", output, 3710)
PY
```

### 连续播放的分配快照

为检查一小时播放中的 RSS 变化，另外从同一段 HEVC 输入重新封装 17 分钟、61,200 帧的本地视频，仍加静音 AAC 和间歇弹幕。仅对测试进程设置 `MallocStackLogging=1`。本次采集到四份有效快照，但播放器在预热后等待终点时超时，未得到完整播放的掉帧统计。这项结果保留为失败，不能用作第二组通过的性能测试。

| 启动后（秒） | 采集前 RSS（MiB） | 完整堆的分配数 | 分配字节 | GLDFenceRec |
| ---: | ---: | ---: | ---: | ---: |
| 75 | 391.97 | 341,696 | 187,856,674 | 52 |
| 375 | 393.66 | 341,643 | 187,953,250 | 52 |
| 675 | 393.62 | 340,593 | 187,884,674 | 52 |
| 975 | 393.75 | 341,673 | 188,097,314 | 52 |

每次用 `vmmap -summary`、`leaks --readonlyContent --outputGraph` 和 `heap -s`，最后一条命令只分析已采集的文件。按分配描述分组后，各次的总数和总字节均与原始堆报告吻合。首尾活跃分配净增 240,640 字节，对象数减少 23 个。四次 `GLDFenceRec` 均为 52 个，没有出现此前与绘制次数一起增长的模式。开启栈记录会影响 RSS，不能直接和未记录时的数值比较，也没有据此确定一小时 RSS 变化的来源。原始证据在 `.build/polish/playback-spaced/`。

#### 把工具耗时和播放时间分开

在同一个隔离 Release 包上保留栈记录，按相同方法重新生成 17 分钟素材，去掉运行中的快照采集。此次播到 1,020.000 秒并正常退出，预热后显示丢帧 1、解码丢帧 0。预热后的单调时钟耗时为 1,014.984 秒，媒体推进 1,014.917 秒，相差 0.067 秒。记录在 `playback-spaced-control/`。

另用同一份 120 秒、7,200 帧、SHA-256 前缀为 `936fcd2db683cc3f` 的输入做五次对照，均以新进程运行，保持 `MallocStackLogging=1`。下表中的时间差为预热后真实耗时减去媒体推进时间。每约 0.2 秒用 `ps` 读取进程累计 CPU 时间，单独列出连续读数不变超过 0.75 秒的区间总长。读数精度与采样间隔有限，这一列只能用于定位工具运行时段。

| 采集内容 | 启动后开始采集（秒） | 时间差（秒） | 累计 CPU 时间读数不变（秒） | 结果 |
| --- | --- | ---: | ---: | --- |
| 不采集快照 | 无 | 0.014 | 0 | 播完 |
| 只采集 `vmmap` | 15、35、55、75 | 3.409 | 3.386 | 播完 |
| 完整采集一次 | 75 | 7.514 | 7.413 | 播完 |
| 完整采集两次 | 15、75 | 14.843 | 14.829 | 播完 |
| 完整采集四次 | 15、35、55、75 | 未到终点 | 29.616 | 超时 |

一次完整采集中，三个工具分别用时 1.280、7.005、0.438 秒。长时间读数不变的两个区间分别从第 75.575 秒和 76.829 秒开始，对应 `vmmap` 和 `leaks`。不能用工具总耗时直接代表播放器的暂停时间。原诊断在预热到约第 5 秒后，等待上限取 70 秒与媒体总时长加 15 秒中的较大值，这些样本的额外时间预算约为 20 秒。以上测试保留原有时限和掉帧标准。日志见 `playback-tool-cost/` 和 `playback-collector-split/`。

在原来的第 75、375、675、975 秒重新完整采集四次，核对视频与 17 分钟对照组的 SHA-256 完全相同，前缀为 `54e197fe5055a75d`。测试再次在第 1,042.558 秒以 `timedOut` 退出。4,834 次进程采样的最长间隔为 0.226 秒，八段超过 0.75 秒的累计 CPU 时间读数不变区间全部始于 `vmmap` 或 `leaks` 运行期间，合计约 30.52 秒。四份堆报告中 `GLDFenceRec` 均为 51 个。原始数据在 `playback-spaced-timed/`。

两个时长的对照均支持快照采集的干扰足以耗尽等待余量。进程采样没有直接读取解码器时钟，无法由此推断每一帧的实际显示时间。所有超时原样保留，不用额外延长等待的做法判为通过。播放流畅度采用前面独立运行的一小时测试，堆快照只用于比较分配情况。

## 2026-12-27 兼容性与播放时序复测

### 交付文件及运行环境

上一节的 `delivery5` 在开发机上可以运行。逐个解析 ZIP 内的 Mach-O 头部时发现，应用声明支持 macOS 27.0，重编译的 libmpv 却要求 27.2。Swift 编译器从宿主机选择了目标版本。仅设置 `MACOSX_DEPLOYMENT_TARGET` 时，Clang 生成 27.0 的目标，mpv 单独调用的 Swift 驱动仍选择 27.2。现在为 Swift 同时指定 `-target arm64-apple-macosx27.0`，构建、输入核验和打包阶段分别检查最低系统版本。打包时还移除了 Xcode 路径和来自原 keg 的多余搜索路径。

- 两次从校验过的源码包重新构建，均从外部传入 27.2 的环境变量来验证配方不依赖宿主机默认值。每轮检查了 219 个对象文件和库文件中的 238 条版本记录，均为 27.0。两轮 libmpv 和版本清单逐字节相同，库的输入 SHA-256 为 `41ac0a7701e7592e597e9a2de79d9bdc55fc69386b1c526243ea1e957a8223f3`。FFmpeg 及其余 43 个库的输入保持原样。原始记录见本机 `.build/polish/deployment/`。
- `delivery6/满屏.app` 和隔离运行副本 `polished6.app` 的主程序 UUID 都是 `0965049C-5610-3220-894D-AE9BBE45A4BA`，28 个 `__TEXT` 区段逐一相同。副本使用独立标识，移除了自定义 URL 注册。主程序的 SHA-256 分别为 `04a1da459341a729c3b5c17437ff37dcba3220ffe5976051ab1588c9ae059649` 和 `8dfe0b213d4cb5ad45d91409d934d60d37fa05b708946a42cf8e243c772da371`。两包使用相同的已签名 libmpv，SHA-256 为 `318200bb5cd9d36c94dbde2975e58dd780fe86cc0d359b186e3ca41d2837e438`。
- 通过 `otool` 核对了包内依赖、RPATH 和系统版本，又从成品 ZIP 直接读取全部 46 个 Mach-O 的加载命令。两项可执行文件和 44 个随附库均为 arm64。最低版本为 11.0、26.0、27.0 的文件分别为 1、16、29 个。44 个库使用 `@loader_path`，两项可执行文件使用 `@executable_path/../Frameworks`，另有一条系统 Swift 路径。所有非系统依赖都能在包内解析。隔离运行时仅给出系统 PATH，应用和 FFmpeg 分别载入 44 和 19 个随附库，没有从 Homebrew 或 Xcode 载入依赖。VideoToolbox 已实际工作。
- 记录在 `delivery6/static.log`、`checks/delivery6-signature.log`、`checks/delivery6-runtime.log`、`checks/port-sections.log`、`checks/portable-zip.log`。以上为版本标记、签名和本机加载检查。运行系统仍是 macOS 27.2.1，未在 27.0 或 27.1 上启动。

### 加载中连续切换暂停和继续

读取暂停值时，文件自己的选项可能已经覆盖刚完成的用户命令。当次轮询随后才会处理纠正该值的 `on_load`。如果把先前的值交给界面，用户紧接着再点一次就可能执行相反的动作。现在在读取前检查加载状态。读到加载中的这一轮不发布暂停样本，也不用它更新弹幕时钟、实况文本或防休眠状态。完成加载与允许引擎入池分别判断。不能确认播放条目身份时，成功加载后可恢复轮询，但引擎不进入复用池。

测试在调用 `loadfile` 后、释放文件选项屏障前开始订阅 `paused`，保留每次变化。初次载入、重新载入、手动暂停、手动继续四个阶段的期望值依次为 `01`、`01`、`0101`、`1010`，1 表示暂停。两个手动阶段都在加载中切换三次，核对了每次引擎回读和播放意图。切换结束后继续观察到引擎完成加载，再核对暂停、实况文本与电源断言。

隔离 Release 三轮的 12 组变化都与预期一致。每轮返回播放时位置误差为 0，暂停后的实况文本分析和继续后的清除各一次。停稳后 1.5 秒内没有新增视频绘制或弹幕提交。第二轮手动暂停在文件加载完成至正式观察开始前有一次画面更新，保留在日志中。原始记录在 `nav-compat/`。旧库缺少播放列表 ID 的分支另以模拟事件验证，没有换用真实旧库。

## 2026-12-27 同址刷新版复测

主程序基于 `aed233d` 及工作区修改，运行机器与前两轮相同。以下数据对应新加入分轨判断和同址缓存保留的版本。测试使用隔离副本，避免注册播放链接或读取正式账户。除明确的旧版对照外，下面的相对记录路径均以本机 `.build/polish/` 为根目录。

| 校验项 | 结果 |
| --- | --- |
| `delivery7/满屏.app` 主程序 SHA-256 | `992875b2ba8a123f9759801bdfc2be11f49ee98db23ab0cd7da400c1317b715a` |
| `polished7.app` 测试主程序 SHA-256 | `8f9d99c852f0469b701f616340ab60eccd5876f7222d31607818613ece79e918` |
| 共同 UUID | `FE67234A-C226-34CB-941B-9433B995C81F`，主程序 28 个 `__TEXT` 区段内容相同 |
| 两包共用的 libmpv SHA-256 | `318200bb5cd9d36c94dbde2975e58dd780fe86cc0d359b186e3ca41d2837e438` |
| Debug 源码指纹 | `0ea8b47cd31c41172520b03c0330b28294b702a1554dfac7ccb2a2f842943bfa` |

与上一节的 `delivery6` 比较，46 个签名二进制文件中仅主程序变动。新包解压后全部为 arm64，最低系统版本均不高于 macOS 27.0。用仅含系统目录的 PATH 启动，应用和 FFmpeg 分别加载 44 和 19 个随附库，无外部依赖路径。静态检查记录为 `delivery7/static.log`、`checks/portable-flow7-zip.log`，运行和签名校验在 `checks/delivery7-*.log`、`checks/flow7-mach.log`。ZIP 校验值和两种配置的用例统计见[功能清单](Parity.md#工具与交付文件)。

### 操作、暂停与截图

- Release 三轮各四个加载阶段，暂停状态序列均符合预期。三轮从资料页返回的位置误差为 0，实况文本分析、继续时清除、显示与防休眠检查均通过。原始报告在 `nav-flow7/`。
- 隔离 Debug 的 45 秒控制测试涵盖暂停、继续、纯音频、恢复视频、跳转、截图、倍速和沉浸布局。纯音频时三个样本的绘制计数固定为 294，进度为 1.003 倍。切到 1.5 倍和恢复 1 倍后分别测得 1.500 和 1.000 倍。全程显示丢帧 4 帧。
- 41 秒 4K60 HEVC 密集弹幕时，第 20 至 24 秒的绘制从原先的 222 帧恢复到 240 帧。截取所在的 1 秒从 42 帧增加到 60 帧。含启动和切换，全程 2 次显示丢帧，稳定段 0 次。两个播放测试均无卡顿、解码丢帧或弹幕 GPU 错误。详见 `playback-flow7/` 和原对照 `playback-verified/`。
- 4K 单次、连续四次和平滑播放截图的 4 秒测量窗，原先有 17、40、5 次显示丢帧，这次均为 0。暂停截图的一次测试在测量窗外有 1 次显示丢帧。13 组固定样本逐像素 RGB 对照完全一致，包括 PQ 和竖屏。单帧封面和每 4 秒一帧的素材都能截取。跳转和切到纯音频时过期的请求没有写出文件，跳转后发出的新请求保存了正确的画面。见 `capture-flow7*`、`capture-edge-flow7*`、`capture-hdr-flow7*` 和 `capture-portrait-flow7*`。
- 快速暂停和继续的两组实际动作间隔为 23.20–56.59 和 8.26–34.83 毫秒。96 次触发状态正确，42 个停稳区间均无进度漂移、额外视频绘制或弹幕提交。这些动作调用播放按钮使用的方法，没有代替实物鼠标或键盘。

固定节奏的两轮各按不同素材顺序运行，每个进程 10 个周期。表中是两轮总数，包含每次操作后暂停、继续和再次播放时的丢帧。此前的[交叉对照](#暂停和继续的最终交叉复测)用于比较优化前后，本次只复测新构建，没有再次交错运行旧版。

| 视频 | 显示丢帧 | 有显示丢帧的周期 | 单周期最多 | 解码丢帧 |
| --- | ---: | ---: | ---: | ---: |
| 4K60 普通 | 13 | 12 / 20 | 2 | 0 |
| 4K60 平滑 | 60 | 20 / 20 | 5 | 0 |
| 1080p30 普通 | 0 | 0 / 20 | 0 | 0 |

4K 平滑模式下反复操作仍会丢帧。逐周期数据在 `flow7-pause/`、`flow7-pause-b/`，快速操作见 `flow7-rapid/`、`flow7-shift/`，汇总为 `flow7-pause-report.json`。

### 原生解码与页面切换

本地 3,840 × 2,160、60 fps 合成视频各播放 60 秒，关闭弹幕，VideoToolbox、高质量配置，绘制目标为 1,744 × 982。两段实播的 mpv 显示和解码丢帧计数在预热后都没有增加。

| 编码 | 预热结束 | 时间推算帧数 | 绘制增量 | 显示丢帧 | 解码丢帧 |
| --- | ---: | ---: | ---: | ---: | ---: |
| H.264 | 5.067 秒 | 3,296 | 3,293 | 0 | 0 |
| HEVC | 5.050 秒 | 3,297 | 3,296 | 0 | 0 |

媒体时间由播放器轮询发布，绘制计数单独读取。表中两列差 3 和 1，未据此推断某个具体视频帧是否在面板上显示。两个进程结束时的累计绘制次数均为 3,604。原始数据在 `flow7-standard/playback.log`。

完成 50 次打开与关闭、200 次页面切换。复用引擎 49 次，结束时旧播放器和视频表面均为 0，50 个层引用指向一个复用层。切页范围为推荐、热门、搜索和下载。另在 120 Hz 内屏请求 60 Hz，每页 600 个条目，以缓存位图连续滚动 30 秒。每组均验证实际位移和反向。共 8 / 5,400 个回调间隔超过 25 毫秒。

| 页面 | 回调/秒 | P99（ms） | 最长间隔（ms） | 超过 25 ms |
| --- | ---: | ---: | ---: | ---: |
| 推荐 | 60.00 | 17.627 | 29.272 | 2 / 1,800 |
| 热门 | 60.00 | 17.659 | 28.678 | 3 / 1,800 |
| 搜索 | 60.00 | 17.162 | 37.486 | 3 / 1,800 |

单独用生产封面路径测试悬停，18 秒滚动期间没有卡片浮起，静止且指针命中后按预期浮起。媒体隔离验证通过。详见 `flow7-standard/stability.log`、`flow7-standard/scroll.log` 和 `media-flow7/`。

### 120 Hz 下的列表开销

以 `aed233d` 为对照。两包交替运行，每个页面 3 对，合计 18 次。窗口 1,280 × 850 pt、2×，每页 600 项，用生产封面加载路径和本地图片。预热 2 秒后以 2,400 pt/s 滚动 18 秒。全部观察到实际滚动和反向，鼠标在窗口内的比例为 100%。下表为各指标的中位数，CPU 为进程累计时间差除以取样间隔，单核满载为 100%。RSS 为定期取样峰值。

| 页面 | 进程 CPU | RSS 峰值（MiB） | 回调/秒 | 回调间隔 P99（ms） | 主线程忙时 P99（ms） | 错失刷新比例 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 推荐 | 89.46 → 60.16% | 411.81 → 291.66 | 118.84 → 119.17 | 14.415 → 13.662 | 12.319 → 8.345 | 0.9718 → 0.6941% |
| 热门 | 89.27 → 59.93% | 407.80 → 290.47 | 119.50 → 119.78 | 13.859 → 12.790 | 12.414 → 8.236 | 0.4167 → 0.1851% |
| 搜索 | 76.28 → 54.00% | 369.19 → 299.17 | 119.67 → 119.89 | 9.018 → 8.540 | 8.487 → 7.615 | 0.2776 → 0.0925% |

各页进程 CPU 相对降低 32.8%、32.9%、29.2%，采样 RSS 峰值相对降低 29.2%、28.8%、19.0%。主线程忙时 P99 均下降。平均回调次数的差都小于 1 次/秒，前面几轮也测到过反方向的差值。推荐页有两轮、热门有一轮出现过超过 25 毫秒的回调间隔，搜索这三轮没有。未证明物理屏幕每帧都已呈现。数据在 `flow7-ab/`。

### 1080p30 进程能耗和弹幕呈现

接通电源，H.264、VideoToolbox、高质量配置，预热后每次约 60 秒。三轮按相同顺序播放空弹幕和含 69 条间歇弹幕的同一段视频。每次有 28 条有效的 `top` 能耗影响样本，该指标不表示瓦数。6 次的显示和解码丢帧增量均为 0。

| 轮次 | 空弹幕 CPU / 能耗影响 | 间歇弹幕 CPU / 能耗影响 | 间歇弹幕确认呈现/秒 | 未确认次数 |
| --- | ---: | ---: | ---: | ---: |
| 1 | 11.24% / 11.14 | 21.07% / 21.10 | 35.91 | 4,146 |
| 2 | 8.82% / 8.61 | 26.93% / 27.20 | 104.34 | 42 |
| 3 | 15.76% / 15.74 | 25.74% / 25.91 | 104.09 | 51 |

首次间歇弹幕测试中，提交 6,296 次，收到 2,155 次带有效时间戳的呈现回调。另有 4,146 次 `presentedTime` 非正值。进入和离开测量窗口时，异步回调可能与提交跨界。开播前 WindowServer 的 10 秒 CPU 均值为 50.29%，后两轮开播前为 8.59% 和 6.58%。没有足够证据把异常归因于系统负载或某一段代码。三轮都没有报告 GPU 错误或渲染跳过，未确认呈现单独列出，不计入视频丢帧。未测量整机功耗或续航。记录在 `flow7-power/`、`flow7repeat-power/` 和 `flow7-power-all.json`。

### 闲置时仍有旧播放器

同一包最初 300 次 4K60 H.264 起停后，第 59 次打开的播放器仍有引用。从第 75 次检查到第 300 次、关闭约 47 秒后，旧播放器一直是同一个。此时旧视频表面已经释放。95 秒时 `leaks` 报告为 0，原有脚本在这个时点没有再读弱引用，无法证明它已释放。

用同一个隔离包复测，先运行 300 次，再打开分配栈记录运行 150 次。这两轮所有弱引用检查点的旧播放器均为 0，95 秒后系统堆里都只有当前的一个播放器。表中 Physical footprint 按 `vmmap` 记录，`leaks` 记录的是工具报告的不可达分配字节数。启用栈记录会改变内存和时间消耗。

| 同一包的测试 | 约 47 秒时旧播放器 | 约 95 秒时堆中播放器总数 | footprint（47 / 95 秒，MiB） | leaks（47 / 95 秒，B） |
| --- | ---: | ---: | ---: | ---: |
| 最初 300 次 | 1 | 未采集 | 432.7 / 164.3 | 400 / 0 |
| 第二轮 300 次 | 0 | 1 | 378.8 / 136.7 | 320 / 0 |
| 记录分配栈 150 次 | 0 | 1 | 427.0 / 214.3 | 0 / 0 |

再次用相同的 150 次带栈设置，在第 75 次观察到两个旧播放器，最早的是第 55 次。仅对本次启动的测试进程用 `leaks --noContent --outputGraph` 在检查点和两次闲置时保存引用关系。95 秒后，`heap --noContent --addresses=PlayerModel` 仍识别到三个对象。一个由当前 `AppModel` 的发布属性持有，另外两个在三个时点都存活，`leaks` 在两次闲置时都报 0。

两个旧对象在 95 秒时各有 96 条工具报告的到根路径。每组均汇入一块 384 字节的闭包上下文，它直接持有旧播放器。其中一组通过 `HoverResponder.callback.spatial.context`，另一组通过缓存的布局子树。`malloc_history` 显示这两个闭包均在 `PlaybackTimeline.timeline(at:)` 内同一位置分配。单独在播放中抓取的图也显示，跟踪指针位置的悬停处理器还包含了进度调整和跳转用的页面闭包。证据足以确定本次复现的引用关系，首次第 59 个对象没有对应的堆图，不能把它的根因也视为已证实。

原始数据保留在本机 `memory-flow7/`、`retention-flow7/`、`retention-flow7-stack/`、`retention-flow7-observer/` 和 `retention-flow7-engaged/`，按对象和闭包核对的结果在 `retention-flow7-observer/held-verified.json`。原始堆图不随安装包或补丁交付。

## 2026-12-27 时间轴修复与交付包

交付文件为 `delivery8/满屏-arm64-本地测试.zip`，SHA-256 为 `30cc1e074bebbde11db11e658826d1780c3945d589ecc24214a4be2e71585ea3`。工作区基线仍为 `aed233d`。运行环境为 M1 Max、64 GiB、内屏 120 Hz、macOS 27.2.1。下文记录路径相对于本机 `.build/polish/`。

| 文件 | 身份校验 |
| --- | --- |
| `delivery8/满屏.app` 主程序 | `1f23dd66ca37f2787f6a197f9e90b80826fa334635a3e39ba5577622bbd44093` |
| `polished8.app` 隔离主程序 | `467520ecd2e17a6b7ca4e9feedb6b574bdd8c71a6943f56207fae5839fe0109e` |
| 共同 UUID | `74B98B39-C80F-39CE-916D-980CAB21DE95` |
| 两包内 libmpv | `318200bb5cd9d36c94dbde2975e58dd780fe86cc0d359b186e3ca41d2837e438` |

隔离副本去掉了自定义 URL 注册并更换应用标识。两个主程序 28 个 `__TEXT` 区段逐一相同，FFmpeg 和 44 个库相同。ZIP 解压后 281 个文件与原测试包一致，46 个签名二进制文件均为 arm64，最低系统版本都不高于 27.0。启动测试仅提供系统 PATH，应用和 FFmpeg 分别加载 44 和 19 个随附库，没有从 Homebrew 加载。未在 27.0 或 27.1 上实机启动。

与上节对照包相比，主程序、资源目录中的 `Assets.car` 与清单、签名封印发生变化。图标源文件未改，`assetutil` 显示目录时间戳及 7 个图标的编译名称和摘要不同，资源数量和尺寸一致。依赖锁和 101 个许可文件与工作区一致。详见 `delivery8/static.log`、`checks/delivery8-*.log`、`checks/flow8-mach.log`、`checks/portable-flow8-zip.log` 和 `checks/flow8-resource-*.json`。

### 时间轴和闲置回收

普通视频和番剧的时间轴不再通过缓冲查询、拖动和跳转动作强持有播放页。悬停回调只保留轨道宽度和预览位置的两个 Binding。生产回调的回归测试故意在无关动作中强持有播放器，单独保留悬停回调时旧播放器可以释放。还验证了改变宽度、边界、非有限值和离开轨道时的行为。

用相同的本地媒体、播放条件和分配栈工具再检查运行中的对象。先后两个进程的活动图里都能识别到 36 个悬停响应器。`malloc_history` 指向时间轴的悬停上下文从 384 字节变为 80 字节。引用树分支由 3 项、约 2.88 KiB 缩到单个 80 字节对象，不再带着两个 1,280 字节的页面动作闭包。这个量只描述一份活跃回调的可见引用，不代表整个进程节省的内存。依据在 `retention-flow7-engaged/` 和 `retention-flow8-engaged/` 的 `callback-references.log` 与分配记录中。

`memory_check.py --observe-pool-expiry` 现在要求完成最后一次采样并收到应答后，用完整名单再次统计弱引用。缺少读数、出现旧播放器或视频表面、引擎仍活动以及异常的层计数均判为失败。普通 300 次起停和记录分配栈的 150 次起停分别耗时 487.5、337.4 秒。两次关闭至少 95 秒后，旧播放器、视频表面、视频层以及历史层引用数全部为 0。没有强制清空引擎池。

| 300 次起停 | RSS（MiB） | Physical footprint（MiB） | DefaultMalloc 活跃（MiB） | IOSurface 驻留（MiB） | IOAccelerator graphics 驻留（MiB） |
| --- | ---: | ---: | ---: | ---: | ---: |
| 第 25 次 | 301.38 | 425.8 | 53.1 | 18.1 | 195.5 |
| 第 100 次 | 326.67 | 373.0 | 54.3 | 18.1 | 185.0 |
| 第 200 次 | 338.23 | 359.4 | 54.9 | 18.1 | 185.2 |
| 第 300 次 | 354.50 | 340.9 | 55.4 | 18.1 | 185.0 |
| 闲置约 47 秒 | 351.91 | 310.5 | 52.6 | 18.1 | 172.0 |
| 闲置约 95 秒 | 337.12 | 101.0 | 39.8 | 4.89 | 1.80 |

第 25 至 300 次之间 RSS 增加 53.12 MiB，活跃分配增加 2.3 MiB。关闭约 95 秒后，footprint 比第 300 次低 239.9 MiB，RSS 仍有 337.12 MiB。几个指标的口径不同，不能相加。两次闲置取样的 `leaks` 先报了 5 个 80 字节分配，合计 400 字节，后报 0。短时报告的来源未确定。

带分配栈的 150 次试验另存了两张堆图。第 25、150 次各有 1 个当前播放器，`GLDFenceRec` 均为 64 个。此前使用同一主程序只更换库的对照中，净增量由 2,120 降至 4，见[同步对象检查](#libmpv-同步对象和悬停回调)。本轮的零增长只适用于这次观察。完整记录在 `memory-flow8/`、`memory-flow8-stack/`、`flow8-memory-checked.json` 和 `flow8-stack-object-counts.json`。

第三轮使用此前复现问题时的 150 次带栈设置。额外采集器只在弱引用检查发现旧播放器时保存引用图，并在约 95 秒使用系统 `heap` 统计全部 `PlayerModel`。本轮耗时 326.1 秒，系统堆里只有当前的 1 个对象，随后应用在最后一次应答后统计到的旧播放器为 0。三轮共 600 次开关，合计 33 个检查点，所有检查点的旧播放器计数均为 0。记录在 `retention-flow8-observer/` 和 `flow8-lifetimes-audit.json`。新判定对丢失、提前、仅包含旧版数据或旧对象仍在的输入均拒绝通过。此前残留曾经间歇复现，有限测试不能保证以后绝不发生。

### 时间轴预览和控制

交付包对应的 Debug 源码指纹为 `3dfb54756cad8d8d3dc531bf396d76123261e3e3cc3209eaa09f0eaf47a73a28`。在 950 × 645 pt 的窗口用 `--ui-seek-preview` 分别取进度条的 1%、50%、99%。普通视频总长 3:00，时间提示依次为 00:01、01:30、02:58，显示对应章节。番剧总长 20:44，提示为 00:12、10:22、20:31。逐图核对了靠近两端的提示位置和边缘。6 张均取自应用窗口，未回退到应用内快照。该方法固定指针所对应的进度值，未模拟物理设备的拖动。证据见 `ui-timeline8-previews.log`、`ui-timeline8-movement.json` 及 `.build/live-private/polish/timeline8-*`。

普通视频的 45 秒动作脚本检查暂停、继续、纯音频、恢复画面、跳转、截图、倍速和沉浸布局。纯音频段绘制计数维持在 297，测得媒体时钟倍率为 1.003，调速和恢复分别为 1.500、1.000 倍。进程全程有 4 次显示丢帧，解码丢帧、卡顿及弹幕 GPU 错误均为 0。见 `playback-flow8/controls/`。

接着使用 HEVC 4K60 本地视频、密集弹幕、进度条预览、切换沉浸布局和一次截图。首次运行的第 10 至 13 秒出现 65 次显示丢帧，同时视频绘制分别只增加 27、46、44 次，媒体时间仍然推进 3 秒。到第 12 秒已记录 45 次，早于第 12.5 秒切换沉浸布局和第 21.3 秒截图。第 20 至 24 秒的截图窗口内实际绘制 240 次，没有新增显示丢帧。全程解码丢帧为 0。保留首次异常，见 `playback-flow8/hevc/`。

同一素材和动作再交替运行 3 对，顺序为旧新、新旧、旧新。对照为 `debug-before-flow8.app`，使用上一节的 Debug 源码指纹。两版的 libmpv 二进制文件相同。每 0.5 秒从系统计数器读取整体 CPU 和 GPU 负载及主显示器状态，仅记录本测试进程的资源计数。按文件写入时间减去末次采样时间近似对齐，精度不足以定位单帧。第 5 秒的两次取样尚未取得丢帧计数，所以早期对照以第 6 秒为共同有效起点，首次有效值另记。总数包含启动和窗口切换。

| 次序 | 版本 | 首次有效显示丢帧数 | 全程显示丢帧 | 第 10–13 秒绘制 | 第 18–40 秒显示丢帧 | 第 20–24 秒绘制 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 修改前 | 1 | 2 | 178 | 0 | 240 |
| 2 | 修改后 | 0 | 1 | 180 | 0 | 240 |
| 3 | 修改后 | 1 | 3 | 178 | 0 | 240 |
| 4 | 修改前 | 0 | 13 | 180 | 3 | 240 |
| 5 | 修改前 | 0 | 3 | 180 | 2 | 240 |
| 6 | 修改后 | 0 | 1 | 179 | 0 | 239 |

没有再次出现相同的 65 帧突发。第 4 轮旧版在第 15 至 16 秒少画约 9 帧并记录 9 次显示丢帧，这一秒的整机 CPU 忙时比例约 93%，GPU 利用率约 77%。当时显示器仍处于活动状态。首次异常没有同一时段的系统计数，不能据此判定那一次的原因。原始记录在 `dense-repeat-flow8/`。

### 暂停、继续和持续期丢帧

Release 三轮的初次加载、重新加载、加载中暂停和加载中继续共 12 组状态序列均匹配预期。实况文本清除成功，返回资料页前的位置误差为 0。Debug 两组快速操作的连续指令实际间隔分别为 23.10–56.91 和 8.42–47.20 毫秒。96 次调用均正确翻转状态，42 个停稳区间均没有额外的绘制、弹幕提交或媒体时间漂移。数据在 `nav-flow8/` 和 `flow8-pause-report.json`。

固定节奏测试与前面一致。每进程 10 个周期，比较第 16 至 56 秒。初次两轮中，普通和平滑模式都曾连续丢帧，1080p30 两轮仍为 0。表中各列分别保留首次的两轮，以及增加系统计数器后以相同条件交替运行的两轮。两种版本只相差时间轴持有关系和内存检查。每个数值对应一个完整进程的 10 个周期。

| 4K60 HEVC | 本版首次两轮 | 此前版本交替复测 | 本版交替复测 |
| --- | ---: | ---: | ---: |
| 普通播放，显示丢帧 | 10、133 | 98、8 | 4、5 |
| 平滑播放，显示丢帧 | 129、37 | 30、29 | 30、25 |

首次普通播放的第二轮显示丢帧中，91 次在恢复后的持续播放阶段记录。首次平滑播放的第一轮在打开平滑选项前就已经出现了集中丢帧。平滑模式会插值或重复画面，渲染次数不能直接换算成实际显示的独立源帧数。

交替复测中，旧版普通播放第 1 轮在第 25 至 32 秒共记录 90 次显示丢帧。这 7 秒按秒聚合的整机 CPU 忙时比例约为 73%、100%、100%、100%、100%、100%、95%，GPU 利用率约为 38%–73%。同版本第 2 轮该 40 秒窗口内，整机 CPU 最忙的一秒约 29%。没有改变系统参数或人为加压。数据只表明同一时段出现了负载峰值和丢帧，不能据此推断具体进程或解释所有波动。四次平滑复测的 `mistimed` 增量，旧版为 20、19，新版为 17、15。各次解码丢帧均为 0。

实测表明不同轮次差异较大，未发现本次时间轴修改后稳定出现的新增丢帧。4K 平滑模式在反复操作时仍存在显示时序问题。原始报告在 `flow8-pause/`、`flow8-pause-b/` 和 `flow8-paired-actions/`。

### 截图与同期对照

最新 Debug 的首轮 4K60 单次截图两次均未增加显示丢帧，普通连拍和平滑截图却分别记录到 33、69 次。对应进程在截图窗口之外还记录到 51 和 48 次显示丢帧，不能将测量窗中的所有丢帧都归因于截图。13 组固定画面逐组与参考 RGB 完全相同，包括两种 PQ 尺寸、竖屏及封面等。跳转和纯音频取消测试通过。原始结果见 `capture-flow8*`、`capture-hdr-flow8*`、`capture-portrait-flow8*` 和 `capture-edge-flow8*`。

另做 35 次交叉复测，分别使用截图优化前的 `capture-stock.app`、时间轴持有关系修复前的 `debug-before-flow8.app` 和本版。相同 4K60 HEVC、弹幕、沉浸布局和 28 秒脚本，连续三轮轮换三个版本的位置。普通截图在 21.30 秒触发，连拍另加 21.35、21.50、21.80 秒的请求。表中为第 20 至 24 秒显示丢帧的计数差，按实际顺序保留各版本三轮数据。

| 动作 | 截图优化前 | 时间轴修复前 | 本版 |
| --- | ---: | ---: | ---: |
| 单次截图 | 17、17、16 | 0、0、0 | 0、0、0 |
| 四次连拍 | 34、34、34 | 0、0、0 | 0、0、0 |
| 平滑播放中单次截图 | 5、4、4 | 0、0、0 | 0、1、0 |

以上 27 次加上 8 次无截图对照，共核对 54 次文件保存。无截图时，时间轴修复前的平滑对照有一轮在测量窗内掉了 1 帧，另外 7 轮均为 0。所有窗口的解码丢帧增量为 0，屏幕在系统采样时均为活动状态。截图优化前的包还使用了较早的库构建，三个版本有多项差异。结果描述完整构建的行为。详见 `shots-cross-flow8/summary.json`、`counters.json` 和逐轮记录。

### Release 播放与列表

使用隔离副本复测本地 H.264、HEVC 两种 4K60 媒体，各播放 60 秒，确认 VideoToolbox 和 1,744 × 982 绘制目标。两次预热后的显示和解码丢帧计数增量均为 0，按原先低于 0.1% 的标准通过。另完成 50 次播放器开关和 200 次切页，关闭时无旧播放器和视频表面，复用引擎 49 次。

| 编码 | 预热结束 | 预热期显示丢帧 | 其后时间推算帧数 | 绘制增量 |
| --- | ---: | ---: | ---: | ---: |
| H.264 | 5.017 秒 | 0 | 3,299 | 3,298 |
| HEVC | 5.050 秒 | 2 | 3,297 | 3,297 |

在 120 Hz 内屏上请求 60 Hz，缓存位图，每页 600 个条目、30 秒，均有实际位移和反向。合计 18 / 5,397 个回调间隔超过 25 毫秒，约 0.33%。上一版为 8 / 5,400，保留差异。日志见 `flow8-standard/`。

| 页面 | 回调/秒 | 回调间隔 P99（ms） | 最长间隔（ms） | 超过 25 ms |
| --- | ---: | ---: | ---: | ---: |
| 推荐 | 60.00 | 21.084 | 29.719 | 7 / 1,801 |
| 热门 | 59.95 | 21.290 | 29.656 | 6 / 1,799 |
| 搜索 | 59.90 | 19.523 | 29.632 | 5 / 1,797 |

再以原提交 `aed233d` 的隔离构建为基准，在同一台机器上、1,280 × 850 pt 窗口中请求 120 Hz。使用生产图片缓存和解码路径、固定本地封面和 600 条记录。每组预热 2 秒，随后以每秒 2,400 pt 运行 18 秒，每页新旧交替 3 对。18 次运行中，指针位于窗口内的比例均为 100%，均验证了实际位移与反向。每次分别计算进程 CPU 时间占比和 RSS 采样峰值，再对三个样本取中位数。单核满载对应 100% CPU。

| 页面 | 进程 CPU | RSS 峰值（MiB） | 回调/秒 | 回调间隔 P99（ms） | 主线程忙时 P99（ms） | 错失刷新比例 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 推荐 | 91.23 → 57.47% | 404.52 → 290.33 | 119.00 → 118.89 | 14.491 → 13.527 | 12.895 → 8.116 | 0.8329 → 0.9255% |
| 热门 | 92.54 → 57.72% | 397.38 → 289.45 | 118.81 → 118.51 | 14.542 → 14.549 | 12.486 → 8.227 | 1.0180 → 1.2951% |
| 搜索 | 76.95 → 52.50% | 372.11 → 297.22 | 119.81 → 119.83 | 9.002 → 8.399 | 8.640 → 7.688 | 0.1851 → 0.1388% |

三个页面的 CPU 相对降幅为 37.0%、37.6%、31.8%，RSS 采样峰值相对降幅为 28.2%、27.2%、20.1%。主线程忙时 P99 都降低了。回调频率分别变化 −0.11、−0.30、+0.02 次/秒。热门页间隔 P99 多了 0.007 毫秒，推荐与热门的错失刷新比例有小幅增加。推荐页三轮中两轮的最大间隔略超过 25 毫秒。没有根据这些数据推断物理显示器上的每一帧都更流畅。逐轮数据和汇总见 `flow8-ab/`。

### 启动与快速滚动

旧包与交付包各预热一次，随后为三个页面分别交替启动 4 对全新进程，共 24 次。用单调时钟，从启动进程前到收到 `PERF environment` 计时。程序在窗口建立、完成测试数据的模型初始化、处理启动页面后输出该标记。文件缓存没有清空。该指标不包括真实账号认证或公网请求，也不代表用户看到首张封面的时间。

| 页面 | 原提交启动中位数 | 本版启动中位数 | 快速滚动有效对数 | 回调间隔 P99（ms） |
| --- | ---: | ---: | ---: | ---: |
| 推荐 | 391.9 ms | 374.0 ms | 2 | 12.681 → 11.699 |
| 热门 | 346.0 ms | 350.5 ms | 3 | 12.936 → 12.150 |
| 搜索 | 337.7 ms | 344.9 ms | 4 | 12.397 → 11.601 |

各 12 次启动的总体中位数为 353.8 和 355.8 毫秒，变化小于不同轮次之间的波动。快速滚动单独使用每秒 5,600 pt、9 秒、600 项、120 Hz 和生产封面路径。24 次都有实际滚动和反向。5 次的指针未全程留在窗口内，相应的 3 对不计入快速滚动中位数，但保留全部启动计时。上表的 P99 是每次回调间隔 P99 的中位数，样本量较小。数据见 `startup-flow8/summary.json` 及各次原始记录。

此前使用 `startup-flow7/` 和 `startup-flow7-resume/` 预演时，两次因指针离开窗口中止了后续采集。交付版改为保留所有启动结果，单独标注未满足指针条件的滚动对照。在每秒 2,400 pt 的正式资源对照中，没有指针离开窗口的样本。

### 滚动时的悬停反馈

使用推荐页、120 Hz 和生产封面路径，四次往返滚动各 18 秒，速度分别为每秒 2,400、2,400、2,405、2,410 pt。指针全程位于窗口内，滚动过程中没有卡片浮起。停稳后两次指针位于卡片上，卡片都恢复了悬停反馈，另两次指针在卡片之外，卡片保持原位。测试只观察当前指针的位置，未向系统注入鼠标事件。记录见 `media-flow8/scroll/hover*-recommended.json`。

### 1080p30 与间歇弹幕

H.264、VideoToolbox、高质量配置及普通电源模式。三轮各先播放空弹幕，再加载同一段媒体上的 69 条间歇弹幕。每次预热后记录 59.88 至 60.03 秒，获得 28 个有效的 `top` 能耗样本。6 次视频的显示及解码丢帧增量均为 0。

| 轮次 | 空弹幕 CPU / 能耗影响 | 间歇弹幕 CPU / 能耗影响 | 弹幕确认呈现/秒 | 未确认次数 |
| --- | ---: | ---: | ---: | ---: |
| 1 | 21.46% / 21.74 | 33.69% / 34.31 | 104.03 | 53 |
| 2 | 18.47% / 18.67 | 28.02% / 28.31 | 104.06 | 52 |
| 3 | 18.95% / 19.20 | 28.80% / 29.07 | 104.07 | 54 |

空弹幕和间歇弹幕的进程 CPU 中位数分别为 18.95% 和 28.80%。窗口系统的 CPU 未计入该数字，另测得的 WindowServer CPU 中位数为 16.37% 和 45.60%。间歇弹幕每次有 6,231 至 6,245 个带时间戳的呈现回调，无渲染跳过、在途超限或 GPU 失败。异步呈现允许跨出取样时间窗，未确认部分仍无法判断实际显示。上轮出现的 4,146 次未确认在本轮没有复现。能耗影响未换算为瓦数或续航。记录见 `flow8-power/`、`flow8repeat-power/` 与 `flow8-power-all.json`。

### 封面的首次读取、缓存和清理

单独把小型测试程序链接到同一次 Release 测试生成的可测试模块，运行原有的 `ImageCache`，临时目录每轮重建。生成 96 张互不相同的 1,280 × 720 JPEG，共 2,078,793 字节。数据源模拟每个请求固定等待 35 毫秒，校验 HTTPS、Referer 和禁用 Cookie。下面是 12 个并发请求取得 512 × 288 解码图片的耗时。首轮预热不计，其余五轮取中位数。

| 读取路径 | 首张完成 | 12 张全部完成 |
| --- | ---: | ---: |
| 无缓存，含模拟等待、解码及存盘 | 47.266 ms | 104.499 ms |
| 新建缓存实例，复用上一轮写入的压缩文件 | 2.600 ms | 26.734 ms |
| 同一实例异步读取已解码的图片 | — | 0.088 ms |
| 依次同步查询相同尺寸的已解码图片 | — | 0.022 ms |

第二和第三次读取没有新的数据源请求。只查询 384 像素版本时不会误命中 512 像素版本。测试未清空系统文件缓存，也不含公开网络、页面布局或屏幕呈现耗时。

再把模拟等待改为 10 毫秒，按每张图三个并发请求混用 HTTP、HTTPS、128 和 512 像素尺寸。288 个请求返回的尺寸均正确，数据源被请求 96 次，同时最多 6 个。核对了全部原始文件字节，破坏其中一个本地文件后重新读取，只请求 1 次就恢复了原始内容。无效图片、HTTP 403、超过 10 MiB、超时这四种失败均未写入图片缓存，恢复后都可重试。最后在首批 6 个请求被挂起时清空缓存，6 个活动请求、90 个排队请求均被取消，未残留图片，随后重试成功。证据在 `cache-flow8/cover.swift`、`cache-flow8/run-1.json` 和 `run-1.log`。

### 交付版一小时实播与睡眠干扰

交付包的首轮 HEVC 4K60 测试未通过，应用返回 `PERF FAIL reason=timedOut`。同一份本地 60 秒视频重复 60 次，视频流直接复制，加入静音 AAC，共 216,000 帧，另加载 3,599 条间歇弹幕。第 5 秒预热完成，VideoToolbox 工作，预热阶段显示和解码丢帧均为 0。此次应用没有输出 `END`，不能计算全程丢帧或判为通过。

测试期间系统发生合盖睡眠及唤醒。7,044 个进程采样中，单调时间末值为 3,621.665 秒，文件记录对应墙钟约 3,673.81 秒。两者相差约 52 秒，包含采样边界差异。排除启动首样本后，唯一低于 10% 的连续 CPU 区间为第 2,081.534 至 2,105.391 秒，46 个样本横跨 23.857 秒，均值 3.22%，前后 25 秒的均值分别为 40.17% 和 38.55%。原始记录见 `playback-flow8-hour/`、`playback-flow8-hour.log` 和 `checks/flow8-followup.json`。

诊断程序从预热完成后开始给 3,615 秒等待媒体到达结尾，正常剩余媒体约 3,595 秒，余量约 20 秒。若这段低活动期间播放停滞，足以超过余量。首轮没有逐次记录媒体时钟或屏幕状态，无法将各次唤醒精确对应到媒体进度，也无法确认超时的唯一原因。此期限仅限性能测试，不能据此判断普通播放会在一小时后自动退出。

#### 无睡眠的一小时复测仍未通过

保持原应用、长片生成方式、1 小时输入、预热窗口和超时条件。主程序、FFmpeg 和输入片段的 SHA-256 以及生成文件的流参数和字节数与首轮一致。只在原进程采样器外部加入墙钟、单调时间、Mach 连续时间和主屏状态。7,019 个采样点均为同一主屏，处于活动、在线、未睡眠状态。连续时间和单调时间均推进约 3,601.36 秒，相差不足 1 毫秒。上轮低活动时段对应的 46 个采样均值为 22.75%。这轮播到媒体末尾，但性能判定为 **FAIL**。

| 预热后指标 | 结果 |
| --- | ---: |
| 媒体时间 | 5.083 → 3,600.000 秒 |
| 由 60 fps 推算的帧数 | 215,695 |
| 视频绘制增量 | 211,548 |
| 视频显示 / 解码丢帧增量 | 4,146 / 0 |
| 丢帧率 / 原上限 | 1.922159% / 0.1% |
| 弹幕提交 / 有效呈现 / 未确认 | 376,028 / 22,623 / 353,406 |
| 在途已满 / GPU 失败 | 1 / 0 |

弹幕回调跨越采样边界。计入预热后，376,601 次提交对应 22,623 个正时间戳和 353,978 个非正时间戳。后者不代表相同数量的视频帧丢失。仅依据屏幕活动状态无法判断播放器是否被其它窗口遮挡。此轮也没有同步记录每秒的整机负载。视频计数约每秒更新一次，结束时额外等待 150 毫秒，未保证覆盖最后一帧。按第 10 至 3,600 秒间的 6,996 个进程样本，CPU 均值为 22.54%，首尾两个十分钟的 RSS 中位数为 332.53、344.03 MiB。

本机报告在 `playback-flow8-uninterrupted/failed-evidence.json`、`clocks-verified.json` 和同目录的应用日志、CPU 和时钟记录。`PERF complete` 只表示程序已完成测试。脚本按视频结果拒绝通过，没有重写历史判据。

#### 窗口遮挡对照

另用相同的 Release 可测试模块制作采样副本。每秒只记录测试窗口的遮挡、所处空间、最小化、呈现预期、时间和渲染计数。另由外部程序每约 0.5 秒取整机 CPU、GPU 和测试进程的计数。播放同一份 60 秒本地 HEVC 4K60，保留实际的未通过结果。

- `sample-open2` 按区间起点计的 46 个遮挡采样区间中，显示丢帧增加 2,268，绘制增加 509，整机 CPU 忙时均值约 29%。`sample-empty1` 为空弹幕，在 45 个遮挡区间中显示丢帧增加 2,071。媒体时间仍在前进。
- `sample-cover1` 使用同一进程的窗口遮挡播放器。在第 33 至 38 秒，即使每秒有 118 至 121 次未确认弹幕呈现，视频仍各绘制了 54 至 61 次。遮挡撤销后又能取得正常弹幕时间戳。遮挡下的渲染节奏并不固定。
- `sample-open1` 窗口可见时第 14、15 秒的视频绘制仅为 14、11 次，弹幕仍有 110、117 次确认呈现。同期整机 CPU 忙时约 91% 和 99%。在不加逐秒观察的隔离包中，间歇弹幕和空弹幕两轮各记录到 10、37 次显示丢帧。另有一次向测试命令传入不支持的 `none` 参数，未进入播放，随后按原接口用 `empty` 复测。

这些分段数据不能反推此前一小时里每次丢帧的原因。窗口被判为可见也不保证视频区域完全无遮挡。证据在 `presentation-probe/probe.swift` 与 `presentation-run/` 中各组的 `playback.log`、`host.csv` 和 `results.json`。

## 2026-12-27 普通帧唤醒与弹幕遮挡处理

当前应用见 `.build/polish/delivery9/满屏-arm64-本地测试.zip`。后文的本机路径均相对于 `.build/polish/`。开发和实测仍在 Apple Silicon、macOS 27.2.1 上进行。保留 `delivery8` 的测试包和失败数据用于对照。

| 交付文件 | 核验结果 |
| --- | --- |
| ZIP | 51,865,253 字节，SHA-256 为 `eb29bea5d17db3a037cffe115f635a358ffda4c528681a085daed658566e6f66` |
| ZIP 中的主程序 | `42f1765f50c2fb24c3f5cebd0e22d8decd110b86e74734af5cfc91ff476dde54` |
| 仅供测试的 `polished9.app` 主程序 | `6c23cf1f42e2690dac8ba52a8b2ab1c076e1fd4e7b19169bb51dfd2bbf33d212` |
| 两份主程序的 UUID | `2ADB09E5-2FB4-3723-94C5-926C9B717E86` |
| 两包内 libmpv | `318200bb5cd9d36c94dbde2975e58dd780fe86cc0d359b186e3ca41d2837e438` |

隔离副本使用单独的标识并移除了 URL 注册，两个主程序的 28 个 `__TEXT` 区段逐项相同。与上轮相比，FFmpeg 和 44 个库未变。所有 46 个二进制文件均为 arm64，已验证签名和最低系统版本声明，解压后 281 个文件与原包相同。在仅含系统路径的 PATH 下，应用和 FFmpeg 分别加载了包内的 44 和 19 个库。启动时硬解与媒体时间推进正常。未实测 macOS 27.0、27.1。证据在 `delivery9/static.log`、`checks/delivery9-*.log`、`checks/flow9-mach.log`、`checks/verified-flow9-zip.log` 和 `checks/portable-flow9-zip.log`。

### 调度与计数规则

- 普通播放可见时，libmpv 有新数据会通知现有串行渲染队列。多个通知可以合并。进入 Core Animation 的两个绘图回调时分别重查播放器状态、帧标志和调度版本。只有仍然有效的普通新帧才可提前绘制。原显示链路和 250 毫秒兜底保留，平滑、重复、重绘和需要等待垂直同步的帧不走提前绘制。关闭前先注销回调再释放通知源。
- 依据承载播放器的窗口判断遮挡，未以应用是否处于前台决定。完全遮挡时停止为弹幕提交新的 GPU 工作，保留低频字形准备。恢复时按当前时钟重画，必要时提交透明画面清除旧弹幕。恢复帧没有有效呈现时间戳时可重试。视频仍需服务引擎。仅凭公开帧标志无法可靠识别所有静态或逐帧操作，所以没有使用会让 mpv 把未实际绘制的画面标作已渲染的 `SKIP_RENDERING`。
- 本地连续播放测试记录窗口可见性、媒体时间、渲染与丢帧、弹幕提交和呈现。沿用原先 VideoToolbox 和总丢帧率低于 0.1% 的门槛，另要求有实际绘制且整个测量窗的可见区间标识相同。中途完全遮挡再恢复，即使恰好发生在两次取样之间，也不能作为连续可见播放通过。用来刻意遮挡的试验保留原始判定，另核对遮挡前、遮挡期间和恢复后的行为。

### 普通帧就绪到进入渲染的等待

为分离新唤醒与其它改动的影响，在一个独立测试副本中使用同一套 Release 可测试模块、播放库和固定 4K60 输入。在 C 桥中记录最近一次 libmpv 更新通知到即将调用 `mpv_render_context_render` 的单调时间差。对照只控制是否向串行队列发送额外通知，原显示链路和轮询工作不变。计时副本没有进入交付包。数据不含解码、GPU 完成、系统合成及屏幕呈现，不代表点击到显示的总延迟。

先做三对间歇弹幕和一对空弹幕进程对照。只有一对有足够长的共同可见区间。该对在启动后第 7 至 54 秒间，满足唤醒门槛且帧标志为单独 `PRESENT` 的成功绘制分别有 2,820 和 2,819 次。等待中位数为 1.901 → 0.039 ms，P95 为 8.320 → 0.105 ms。两个进程预热后的显示丢帧分别为 0、1。其它三对在相同秒段不足 10 秒或少于 300 帧，均保留数据并从这一统计中剔除。见 `wake-probe9/` 和 `presentation-run9/latency-8.json`。

为降低不同进程之间遮挡和整机负载的影响，另用 4 个独立进程，每 5 秒交替开关一次通知。取第 10 至 50 秒的 8 段，每段两端各去掉 100 毫秒。以相邻的两段为一对，要求两段各有至少 210 个满足上述条件的样本。第 1 个进程没有可用对照，其余三个进程共 12 对，关闭与开启各有 3,404 和 3,413 帧。下表为每个进程内合并有效对照后的百分位数，单位为毫秒。

| 进程 | 样本 | 等待中位数 | P95 | P99 |
| --- | --- | ---: | ---: | ---: |
| 2 | 间歇弹幕 | 4.011 → 0.031 | 5.641 → 0.052 | 6.625 → 0.068 |
| 3 | 空弹幕 | 2.620 → 0.035 | 4.293 → 0.048 | 4.462 → 0.065 |
| 4 | 空弹幕 | 1.670 → 0.039 | 7.631 → 0.071 | 8.926 → 0.147 |

三个进程内中位数再取中位数，结果为 2.620 → 0.035 ms。第 2、4 个进程预热后仍分别有 29 和 77 次显示丢帧，第 3 个为 0。该对照说明主机更快开始处理已经到达的帧，不能说明视频输出总是按时或没有丢帧。记录在 `wake-epochs9/` 和 `presentation-run9/epoch-verified-4.json`。

### 窗口遮挡、弹幕恢复和截图

`presentation-probe/` 和 `presentation-probe9/` 的 Swift 采样源码相同，分别链接上轮及本轮的可测试模块。用同一进程的窗口在第 15 至 38 秒盖住播放器。取第 17 至 36 秒的 20 个采样点，两版均确认整个窗口被遮挡，媒体时间都推进 19 秒。间歇弹幕的 GPU 提交从 1,974 次降为 0，未确认呈现从 1,951 次降为 0。恢复后第 40 至 57 秒间，新版有 1,756 次确认呈现。两次运行整机 CPU 忙时均值分别为 29.4% 和 59.8%，全程显示丢帧分别为 18 和 161，没有用它们推导视频帧率收益。另一轮空弹幕对照中，新版虽然显示和解码丢帧均为 0，仍因遮挡判为不满足连续可见条件。

两版全程可见、带逐秒采样的普通播放仍各有 42、49 帧显示丢帧。去掉额外观察程序，在两份隔离包中分别为 139、82 帧。8 次均未满足原始丢帧或当前可见性条件。观察程序和签名应用的对照次序相反，且多次有整机 CPU 接近满载的时段。数据不能证明丢帧稳定下降。记录在 `presentation-run9/comparisons-8.json`。

另将采样间隔缩短至约 200 毫秒。在窗口被盖住时，正常播放截图和暂停后跳至第 30 秒再截图均取得非空 3,840 × 2,160 画面。暂停时隐藏弹幕和暂停后跳转两组，重新露出窗口后约 0.2、0.6 秒内分别观察到新的弹幕呈现确认。暂停时媒体时间保持不变，随后均可继续。独立跳转组在撤掉测试遮挡后仍观测到窗口完全被盖住，因此只能确认跳转成功且音频继续前进。上述是操作检查，不能替代持续播放验收。见 `presentation-actions9/` 和 `presentation-run9/action-audit-4.json`。

### 平滑播放在不可见片尾的停滞

`action-smooth` 组在第 56 秒后再次完全遮挡。音频结束后，视频时间每秒只推进约 0.04 秒，最后停留在 59.32 秒附近并超时。为了排除临时操作的影响，用相同的 HEVC 输入生成了 18 秒、1,080 帧的 4K60 片段和等长静音 AAC。观察副本在媒体时间超过 1.2 秒后打开平滑，在约第 9 秒隐藏或盖住播放器。对照与试验见 `presentation-run9/ends-13.json`、`presentation-tail9/` 和 `presentation-finish9/`。

- 两次正常可见的平滑播放均抵达真实片尾，最后一次取样分别在进程时间约 20.0、19.2 秒。显式隐藏视图的普通模式分别约 20、21 秒。显式隐藏的平滑播放一次超过应用测试时限，另一次约第 33 秒才到片尾。后一次在第 29.6 秒解除隐藏时，视频时间尚为 14.75 秒。
- 只遮住窗口时，`tail-7` 从第 20 至 40 秒的视频时间由 17.10 走到约 17.92 秒，视频绘制没有增加，VO 丢帧计数增加 98。另一轮仍能绘制，约第 19.2 秒抵达片尾。窗口被盖住时，系统是否继续分发足够多的可绘制时机并不稳定。
- 当前 libmpv 的 `vo_libmpv.c` 在一次交换中最多等 200 ms。当新的帧始终没有被消费时，过期后只能处理约 5 个刷新时机/秒。在 120 Hz 的 `display-resample` 下，约为 0.0417 倍的推进速度，与这段记录吻合。音频排空以后，`avsync` 变为 0 也不能证明画面跟上了音频。
- 对照副本另试了仅在隐藏期间切换到音频同步。一次到约第 25 秒才完成，最大音画偏差约 2.91 秒。没有把改变用户的平滑选项、提前结束视频或增加测试超时作为修复。所有未连续可见的用例都保留原有性能失败判定。

首轮测试进程在持续不出画后曾改为读取重置后的状态，因而没有得到原片的 `END` 记录。后续使用带播放身份、进度和下一集倒计时观察的独立副本。没有从单次超时推断真实节目必然跳过或卡死。

## 2026-12-27 平滑播放隐藏时的测试构建

单独构建的 arm64 测试包位于本机 `.build/polish/delivery10/`。版本号保持不变，使用临时签名，未替换已安装的应用。下列文件均为 SHA-256。

| 文件 | 校验值 |
| --- | --- |
| 满屏-arm64-本地测试.zip | `099e0beebfef9e728f4c616f21aec8aae76c2d2b0f9d4090b8be26b75e039007` |
| 满屏.app 主程序 | `cb1cdb13d09b9032c7a2626ad971151ae01bd8a14a81998bee0a92acf727a39a` |
| 隔离测量副本主程序 | `7d04b35a4786d381c8245f8e16fba17db17dc995413a3a39a5a64b2cf7f07494` |
| 包内 libmpv.2.dylib | `318200bb5cd9d36c94dbde2975e58dd780fe86cc0d359b186e3ca41d2837e438` |

主程序和测量副本的 UUID 均为 `89B1B701-A7DA-3DC5-81F1-5708AD346621`，28 个 `__TEXT` 区段相同。46 个可执行文件和库均为 arm64，最低版本声明最高为 macOS 27.0。解压并逐一比较 281 个文件，临时签名和二进制清单校验通过。用系统 PATH 启动，应用加载了 44 个包内库，FFmpeg 加载了其中 19 个，均未从 Homebrew 或 Xcode 加载库。启动探针确认 VideoToolbox 解码且媒体时钟前进。该验证在 macOS 27.2.1 完成，未在 27.0 或 27.1 启动。详见 `delivery10/static.log`、`checks/delivery10-*.log`、`checks/flow10-mach.log`、`checks/verified-flow10-zip.log` 和 `checks/portable-flow10-zip.log`。

### 背景平滑播放的时钟

仅当视频表面仍附着在窗口、有视频轨、播放中、启用平滑、完全不可见且有有效刷新率时，才用独立计时器代替窗口绘制节拍。普通模式的帧唤醒和可见模式的显示链路保留。换显示器、暂停、纯音频、停止或恢复可见时重新判断，旧的回调凭版本号失效。错过计时不会集中补发。

每个离屏时机最多从 mpv 消费一帧，复用 160 × 90 的帧缓冲区。截图需要画面时，改在同一时机使用请求尺寸绘制。只有实际绘制才会提交一次交换，离屏计数不进入窗口渲染计数。不修改用户的平滑设置，也不通过提前报片尾缩短耗时。代价是平滑播放在后台仍需做视频处理。暂停、纯音频或不再附着时应停止这一节拍。

`PERF playback SAMPLE` 和最后一行渲染证据分别记录离屏启停、节拍、绘制、错误和交换。连续可见性仍单独考核。下文刻意隐藏的样本用于验证时间、状态和画面恢复，均保留原有的性能判定。完整应用与另行链接的测试探针分开标注。

### 平滑播放的片尾和恢复画面

用同一套可测试 Release 模块和包内 libmpv，另行链接本地探针。每个样本启动一个独立的非活动进程，合成媒体长约 18 秒。视图隐藏通过 AppKit 触发，窗口遮挡由同一进程的另一扇不接受点击的窗口实现。遮挡只持续 4 秒或持续到片尾。约每 200 毫秒采媒体和主机时间，在操作点按剩余播放时间估算结束时刻。该差值包含取样误差，不是逐帧精密测量。终点另核对原始 `END`、播放身份、解码和进程退出，自动连播另观察 `eofReached`。

- 9 组 4K60 HEVC 中有 8 组平滑播放。包含正常可见、整个尾段隐藏、完全遮挡、解除隐藏和恢复可见。平滑模式的 8 组到达 17.994 至 18 秒，最后一次取样与预计片尾相差 0.016 至 0.131 秒。两组持续可见的平滑播放仍有 3、7 帧 VO 丢帧，均超过 0.1% 门槛。
- 再测 7 组平滑播放的 720p H.264，分别是 24、25、30、24000/1001、60000/1001 fps、24 fps 纯视频和含 33.33、66.67 ms 两种帧间隔的可变帧率。视频走到 17.958 至 18 秒，取样相差 −0.040 至 +0.200 秒。隐藏区间的推进比例为 0.993 至 1.002。可变帧率用包时间戳核对，不套用恒帧率分母评价画质。
- 上述 16 组中 13 组进入离屏路径，离屏绘制与交换均为 12,452 次，失败 0 次。16 组都没有解码器丢帧或进程超时。15 组平滑播放在时长检查通过，不代表连续可见性能通过。见 `presentation-run10/tail-verified-16.json`、`offscreen-audit-16.json` 和 `ends-9.json`。
- 4K60 单独在 0.5、0.75、1.25、1.5、2 倍速测试平滑隐藏。以剩余媒体时长除以倍速，最后一次取样相差 0.001 至 0.269 秒。2 倍速有 253 帧 VO 丢帧，隐藏时报告的最大音画偏差约 307 ms。反复隐藏再恢复 6 次的平滑场景，离屏节拍也启动 6 次，恢复后重新出画。另一次最小化指令未使窗口进入最小化，另一条移出窗口列表的命令提前结束整个测试进程，不算通过。初版分析把尚未建弹幕层的负计数当成 GPU 错误。复核仅允许首秒内、尚无媒体进度和绘制、两项弹幕计数同时缺失的初始化记录。参见 `lifecycle-checks-10.json` 和 `lifecycle-validated-10.json`。
- 另用一段蓝、绿、红的三段色标检查实际窗口。对视图隐藏和整窗遮挡分别测平滑播放及暂停跳到 13.2 秒，再加一次普通模式的视图隐藏。用进程号和窗口号核对采集目标，5 组共 15 帧的中心区域，均依次得到蓝、绿、红三种预期颜色。两次暂停恢复时截到的是跳转后的绿色画面。只核对取样时实际画面，未测量恢复后的首个物理刷新。见 `presentation-colors10/marker-report.json`。

### 普通模式片尾仍有延迟

同一轮 `tail-08-hidden-normal` 于媒体时间约 9 秒隐藏，画面渲染计数停在 548，窗口不再驱动正常绘制。音频排空后视频继续慢行，18 秒视频实际比按剩余时间推算的片尾晚约 3.63 秒，VO 丢帧 525，最大音画偏差约 1.88 秒，解码丢帧 0。此时主机 CPU 平均忙时 23.1%，峰值 32.7%。关闭平滑后没有独立节拍，普通更新唤醒也仅在露出时有效。libmpv 的交换等待可能超时，过期帧还会被主动舍弃，VO 数不能直接换算成超时次数。

4K60 普通模式另两次 1 倍速隐藏均复现，分别迟 5.93 和 5.92 秒，1.5 倍速迟 8.79 秒，2 倍速迟 10.46 秒。只隐藏 4 秒时，隐藏阶段的平均速度仅 0.637 倍，解除后重新追上。普通模式 7 组 720p H.264 都走到片尾，仍报告 193 至 530 次 VO 丢帧。详见 `presentation-run10/baseline-validated-5.json` 和 `default-verified-12.json`。后一个文件的 `offset` 用 1 倍速估计，非 1 倍速数据以上述修正了除数的文件为准。

### 连播、取消和真实片尾

用链接 Release 可测试模块的 AppKit 驱动，创建真实的 `AppModel`、窗口和播放页，载入 18 秒的 4K60 本地文件。记录第一次进度、倒计时出现、播放器明确报告的 EOF、切换所选分段以及下一段的硬解和绘制。自动推进和取消均使用应用自身的实现。未对网络发送任何媒体请求。

首次驱动在下一分段的元数据就绪后才提供本地媒体。离线样本会跳过实网媒体加载，应用重新订阅时仍读到旧片的片尾位置，继续触发倒计时。驱动检查报 `next-isolated`，该检查同时考察倒计时和媒体隔离，不能由此推断失去隔离。调整后的驱动在发布新清单时供应本地媒体，与实际加载一样，在订阅新进度前重置旧时钟。检查新分段只加载一次、无额外倒计时、隔离有效、无旧 EOF，并要求第二段有新画面且播放超过 1 秒。保留两套原始日志 `presentation-next10/`、`presentation-next10b/`。

平滑播放可见和隐藏两次均在约 16 秒出现倒计时，18 秒附近报告真实 EOF，倒计时开始 8.04、8.03 秒后选择下一分段，分别确认 133、141 次后续绘制。主动取消后观察超过 9 秒，仍在当前分段。普通模式隐藏后实际 EOF 两次分别迟约 5.09、6.39 秒，另用保留窗口进程的驱动将整窗移出窗口列表，平滑与普通模式相对 18 秒的偏差为 −0.015、+5.898 秒。见 `presentation-window10/summary.json`。

另用 60 秒 4K60 文件反复验证平滑播放。第 12 秒至第 32 秒用同进程窗口遮挡。六组分别验证截图、暂停后跳转截图、播放中跳转、暂停并关闭弹幕、纯音频往返和关闭后再开启平滑模式。六组均能继续播放，恢复后可看到新的视频画面和弹幕。播放中和暂停跳转后均取得非空的 3840 × 2160 画面，耗时约 71 和 21 ms。六组的离屏绘制和交换最终相等，无离屏失败。暂停和纯音频期间离屏节拍已停。跳转可重置 mpv 的 VO 丢帧计数，不能把跨跳转的差值当作完整播放质量。记录见 `presentation-run10/action-audit-6.json`。

另测了 15、60、120 fps 的 720p H.264，以及 18 秒画面配约 12 秒音频、12 秒画面配约 18 秒音频。10 个样本均走到片尾。默认模式 120 fps 隐藏后仅约 0.496 倍速，迟 8.759 秒，VO 丢帧 1,054。其余 9 个样本均在预计剩余时长约 0.56 秒内结束。以完整容器时长衡量片尾，视频轨先结束时不要求 12 秒后还有视频帧。详见 `presentation-run10/edge-verified-10.json`。

## 2026-12-27 普通播放与后台恢复

测试包在本机 `.build/polish/delivery11/`。主程序与隔离副本的 UUID 均为 `8213A11F-1869-3C22-A806-2BC89FCF43DD`，28 个 `__TEXT` 区段逐项相同。隔离副本更换包标识并去掉 URL 注册，另行链接的测量探针在下文单列。完整包使用本地临时签名，没有替换系统内的应用。

| 测试用文件 | SHA-256 |
| --- | --- |
| 满屏-arm64-本地测试.zip | `f017cb72ac60acf911beb822d1b2d61699afced04b214442e6b438857885a543` |
| 满屏.app 主程序 | `02bcb4f4c98213b38f69990e6a964410e3aa2ad366ff932bd9c5d639bd2d72a6` |
| 隔离副本 polished11.app 主程序 | `ecf9e98298f4edfe480e8f530ee96ea05b380f26a53744f10a11d65a07557f5a` |
| 包内 libmpv.2.dylib | `318200bb5cd9d36c94dbde2975e58dd780fe86cc0d359b186e3ca41d2837e438` |

ZIP 中 344 个条目均标记 UTF-8，CRC 正常，解压的 281 个文件与原包一致。签名、清单和依赖闭包检查通过，46 个二进制文件均为 arm64，主程序之外的 FFmpeg 和 44 个动态库与上轮相同。系统 PATH 下分别从包内载入 19 个库和 44 个库，未加载 Homebrew 或 Xcode 路径的库。实际启动后确认 VideoToolbox 和进度。运行环境仍为 M1 Max、64 GiB、macOS 27.2.1、内屏 120 Hz、2 倍缩放。最低版本声明为 27.0，未在 27.0 或 27.1 实机启动。证据见 `delivery11/static.log`、`checks/delivery11-runtime.log`、`checks/flow11-mach.log`、`checks/verified-flow11-zip.log` 和 `checks/portable-flow11-zip.log`。

### 普通模式和刷新时钟切换

普通模式由音频计时。窗口完全遮挡或表面隐藏时，实际视频更新唤醒串行渲染队列。进入不可见状态先检查已排队的帧，保留原有的 250 ms 兜底。取到真实待绘制帧后，用小帧缓冲区绘制并立即回报一次交换。没有画面时不启动高频轮询。对于平滑模式，或刚切回普通模式但仍有上一帧待交换、下一帧仍要求 `BLOCK_VSYNC` 的情形，使用每次刷新最多一个有效绘制时机的计时器。准备截图目标前后都检查帧标志。写入可见屏幕、后台离屏绘制及弹幕呈现分别计数。

| 诊断项 | 如何核对 |
| --- | --- |
| `offscreenActive`、`offscreenTimer` | 分别表示由离屏路径接管视频、刷新计时器已启动。普通后台播放应能出现前者为 1、后者为 0 |
| `offscreenStarts`、`offscreenStops`、`offscreenTicks` | 刷新计时器的启停和有效节拍，普通稳态无需刷新节拍 |
| `offscreenEventFrames`、`offscreenWakeFrames` | 普通路径立即回报交换的帧数，其中真正由更新通知触发的数量单列 |
| `offscreenPacedFrames`、`offscreenFrames` | 按刷新节拍绘制的帧数，以及普通路径和按节拍绘制之和 |
| `offscreenSwaps`、`offscreenFailures` | 实际完成的离屏交换、失败次数。节拍间允许有一笔未回报交换，停止后应完全排空 |

以下关心片尾时间、窗口和音轨切换的试验，使用独立的本地测试驱动。以应用的 `PERF playback END` 评价持续可见的画质，要求整个预热后时段的暴露状态连续、实际绘制、VideoToolbox 解码、总丢帧低于 0.1%。故意隐藏时保留 `continuous=0` 和 `result=FAIL`。功能结果与画质判定分开统计。

### 片尾、恢复和音画偏差

承接前两轮的本地 18 秒样本，将媒体时间、系统时间、遮挡、可见绘制、弹幕提交、离屏绘制、真实 EOF 和下一段提示分开记录。包括 4K60 HEVC 和多种 720p H.264、15 至 120 fps、变化帧间隔、音轨提前结束或视频轨提前结束、纯视频和 0.5 至 2 倍速。每次只启动一个媒体进程。按操作时剩余媒体时长除以倍速推算结束时刻。观察器约每 200 ms 取样。表中的时间差已有这一量级的误差。

| 片尾观察 | 普通模式 | 平滑模式 |
| --- | ---: | ---: |
| 收到真实 EOF | 20 / 20 | 26 / 26 |
| 时间差中位数 | +0.114 秒 | +0.118 秒 |
| 时间差范围 | −0.100 至 +0.724 秒 | −0.085 至 +0.240 秒 |
| 离屏绘制 / 交换 | 7,383 / 7,383 | 22,644 / 22,644 |
| 离屏计时器启动 / 停止 | 0 / 0 | 39 / 39 |
| 解码丢帧、离屏失败 | 均为 0 | 均为 0 |

普通模式有 7,381 帧由实际更新通知触发，另 2 帧由其他事件检查带动。没有常驻的离屏刷新任务。平滑模式在每个有效节拍至多绘制一次。总计 46 次均在 1 秒内达到预计片尾，44 次故意切换可见性，另两次为持续可见的平滑模式，预热后分别有 3、9 帧 VO 丢帧。**46 条原始持续可见画质判定都是 FAIL。** 该组用于核对片尾和绘制行为，不计入持续可见画质通过数量。

- 原 `tail-08-hidden-normal` 的结束偏差由 +3.633 秒降为 +0.115 秒。该次隐藏后有 523 帧由更新通知触发，交换 523 次。预热后 VO 计数增加 8，观察到这 8 次集中在切换附近。前后两个 1 倍速 4K60 普通对照 `baseline-1`、`baseline-8` 的偏差由约 +5.93、+5.92 秒降到约 +0.13、+0.12 秒。720p120 普通模式由 +8.759 秒降到 +0.165 秒，VO 丢帧 1,054 → 6。
- 共 38 次 1 倍速试验，结束偏差在 −0.100 至 +0.240 秒。遮挡或观察区间内有音频时，采到的绝对 `avsync` 最大约 25 ms。这一读数有更新周期，不能当作每一帧的同步上界。0.5、0.75、1.25、1.5 倍速试验也都在上述时间范围内。
- 4K60 的 2 倍速试验暴露了另一项问题。普通模式虽从晚 10.46 秒改善到晚 0.72 秒，中段速度仅约 1.78 倍，最大音画差约 1.66 秒。平滑模式末段速度仍约 2 倍，但两种模式预热后的 VO 丢帧分别达 607 和 202。该普通样本在窗口隐藏前已出现每秒仅约 9 次实际绘制。保留 `baseline-validated-5.json` 中的进度失败。

逐项结果在本机 `.build/polish/presentation-run11/`，包括 `combined-tails-46.json`、`offscreen-audit-46.json`、`tail-verified-16.json`、`default-verified-12.json`、`lifecycle-validated-8.json` 和 `edge-verified-10.json`。先前的临时离屏分析脚本仍假定只有平滑模式可以接管视频，首次运行触发断言。更新脚本后分别检查普通模式刷新节拍为零、事件帧数、唤醒子集、平滑帧数、两类帧之和和待交换数量。没有更改播放器的判定。

### 切回后台画面和自动连播

色标覆盖普通与平滑、直接隐藏视图与完全遮挡、播放中与暂停后跳转共 8 种组合。24 张由测试进程 PID 和窗口号确认的画面按蓝、绿、红顺序出现。暂停跳转的 4 次，恢复后的绿色与 13.2 秒位置一致。屏幕合成器的采集过程本身有延迟，无法据此判断恢复首帧的显示时间。详见 `presentation-colors11/marker-report.json`。

采用前述按新清单加载本地片段的驱动。3 次正常连播的倒计时在约 16.02 至 16.10 秒出现，8.03 至 8.06 秒后选中下一分段。正常可见平滑、隐去画面的平滑和普通模式各一次，第二段都硬解并绘制了至少 65 次。另一次隐藏时取消，以及两次把整扇窗口移出屏幕后取消，均在倒计时原定结束后继续停留在当前分段。普通模式将整窗移出屏幕后，实际 EOF 相对首次观察到播放后的第 18 秒偏差约 −0.010 秒。旧版同一检查迟 5.898 秒。详见 `presentation-next11b/summary.json` 和 `presentation-window11/summary.json`。

非活动进程两种激活策略下尝试 `miniaturize` 和 `performMiniaturize`，系统报告的 `isMiniaturized` 仍为假。通过后台启动的独立窗口复核也相同。因此另用测试窗口替身报告最小化状态并投递仅在进程内生效的 AppKit 通知。两种模式各测自动推进与取消，4 次均符合预期。该项只验证应用的处理，未验证真实 Dock 动画、焦点或系统最小化操作。记录在 `presentation-miniModel11/summary.json`。

还在每种模式中连续执行一组状态切换，共 2 个进程、每个 21 个检查点，包含暂停、跳转、纯音频开关、连续切换平滑选项 20 次、换片、独立 AAC 音轨、换回视频、快速隐藏恢复 12 次、恢复可见后截图及再次移入后台时停止。暂停和单独音轨阶段离屏绘制、节拍不再增加。隐藏视图拒绝截图，恢复后可取得 3840 × 2160 的图像。停止后两组分别完成 293、602 次离屏绘制，交换数与之相同，失败为零。见 `presentation-transition11/normal.log`、`smooth.log`。

### 高倍速连续可见对照

为查明 2 倍速下的卡顿，保持内屏 120 Hz、最高质量配置、VideoToolbox、1744 × 982 目标、默认音频同步或用户选择的平滑模式，分别运行 15 个约 18 秒素材的独立进程。120 fps 素材用同一批 4K60 编码帧压缩时间戳间隔后封装，不能代表原生相机的 120 fps 拍摄。除专门的纯视频试验，音轨为合成 AAC 静音。15 次预热后均连续可见。分段统计取媒体时间约 5.1 至 15.9 秒间的成功绘制调用，可能含重绘或插帧。整段 VO 计数从预热后开始。音画差来自播放器周期性更新的统计值。

| 输入和模式 | 每秒绘制调用 | 最大绝对音画差 | VO 丢帧 |
| --- | ---: | ---: | ---: |
| 4K60 HEVC 普通，1 倍 | 60.00 | 8 ms | 0 |
| 4K60 HEVC 普通，1.5 倍 | 89.59 | 15 ms | 9 |
| 4K60 HEVC 普通，1.75 倍 | 104.18 | 4 ms | 6 |
| 4K60 HEVC 普通，1.9 倍 | 110.16 | 2 ms | 27 |
| 4K60 HEVC 普通，2 倍两次 | 114.99、21.54 | 45、412 ms | 50、567 |
| 4K60 HEVC 普通，2 倍空弹幕 | 9.23 | 791 ms | 654 |
| 4K60 H.264 普通，2 倍 | 12.67 | 1,876 ms | 615 |
| 1080p30 H.264 普通，2 倍 | 59.99 | 5 ms | 0 |
| 1080p60 HEVC 普通，2 倍 | 119.61 | 4 ms | 2 |
| 4K120 HEVC 普通，1 倍 | 94.99 | 80 ms | 330 |
| 4K120 H.264 普通，1 倍 | 62.28 | 604 ms | 713 |

另测的 4K60 HEVC 纯视频 2 倍约每秒绘制 80 次，VO 丢帧 206。两次平滑模式 2 倍约每秒绘制 120 次，HEVC 和 H.264 的 VO 丢帧仍分别为 23、343。全部 15 项中 2 项达到持续可见画质门槛。见 `presentation-run11/speed-control-report-15.json`。

4K60 的 2 倍速和 4K120 的 1 倍速，平均每帧预算都只有约 8.33 ms。当前 mpv 中的 `video/out/vo.c` 会在宿主收到待绘制帧前就舍弃已经过期的普通帧。为避免画面长时间静止，距离上次刷新约 100 ms 后会放行。可见区间约每秒 9 至 10 次绘制与这条路径吻合。仅凭解码丢帧为零或主机平均忙时低，无法断定解码、提交和同步环节有充足时间。

### 后台两版交替实播

保持相同的 Swift 探针源码、libmpv、输出尺寸、普通播放设置和合成媒体，分别链接加入普通后台处理前后的可测试模块。每对交换起始顺序，观察遮挡操作后第 1 至第 8 秒。检查操作前的可见性、操作后窗口状态、显示器状态、播放身份和取样间距。10 对均符合条件。下表为各组中位数，时间差为最后一次观察到结束的时刻减去预计时刻。每个样本都明确报告 EOF。

| 条件 | 对数 | 片尾偏差，秒 | 预热后 VO 丢帧 | 进程 CPU | 整机 GPU 忙时 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4K60 HEVC 隐藏 | 3 | 5.615 → 0.133 | 527 → 0 | 10.63% → 39.82% | 0.21% → 47.46% |
| 4K60 HEVC 遮挡 | 3 | 0.123 → 0.108 | 0 → 0 | 39.61% → 38.07% | 48.93% → 47.43% |
| 720p120 H.264 隐藏 | 2 | 7.704 → 0.073 | 1012.5 → 6.5 | 12.08% → 47.83% | 0.64% → 19.49% |
| 720p24 H.264 隐藏 | 2 | 0.125 → 0.124 | 194.5 → 0 | 10.80% → 19.12% | 2.78% → 7.79% |

旧版直接隐藏时没有按时处理视频，较低开销包含停滞和丢帧的影响。被另一窗口盖住的 4K60 旧版仍向窗口绘制，观测区间绘制次数中位数为 408，新版为 0。上述处理恢复了媒体节奏，后台的实际绘制仍消耗 GPU。整机 GPU 数值包含其他进程，不能从该指标推出应用功率或续航。

进程 CPU 以一个核心满载为 100%。最初临时分析脚本误将 `proc_pid_rusage` 的进程 CPU 原始时钟刻度按纳秒计算，数值过低。使用本机 `mach_timebase_info` 的 125/3 纳秒每刻度重新计算，用 4 段含忙时和闲置的独立进程测量交叉核对 `getrusage` 和 `CLOCK_PROCESS_CPUTIME_ID`，误差均小于 0.02 ms。采用 `clock-rate11/confirmation.csv`、`presentation-run11/fair-calibrated-20.json` 和 `speed-calibrated-report-15.json`，请勿使用旧的 `fair-paired-20.json` 和 `speed-control-report-15.json` 中的进程 CPU。其他采用应用采样器的列表和长时 CPU 不走这条换算路径。

### 高倍速的供帧和渲染时序

在本地独立编译的 C 桥副本记录更新通知、进入 render、返回、回报交换前四个时刻，以 `mpv_get_time_ns` 校准应用与库的时钟。使用该库中的目标时间单位与时基实测比对。只在调用前读到单个 `PRESENT`、能够关联更新通知和交换的普通帧上比较。通知之间没有交给应用的帧不进入耗时分布。

- 第一个 H.264 4K60 2 倍速对照中，53 个合格调用的通知至开始绘制 P95 为 0.122 ms，开始绘制到回报交换前 P95 为 3.952 ms，两段和无一次超过 8.33 ms。收到通知时相对目标时间的迟到 P95 已达 862 ms。有 52 个相邻绘制间隔超过 100 ms。该区间平均每秒仅 9.14 次绘制。这个现象需要从上游供帧查起。
- 两次相同媒体的初始配置为 659、579 次 VO 丢帧。只调整硬解线程到 2 或 8 仍有 549、619 次，启用解码丢帧和 VO 丢帧仍有 568 次 VO 丢帧。另测宽限 3 ms 两次分别有 277、600 次 VO 丢帧。
- 独立解码队列上限为 1、2、4 帧的实验各有一次 H.264 试验，VO 丢帧分别为 1、3、0。改用更高帧率的素材并不能保证结果，例如 4K120 H.264 的单帧队列试验仍丢 1,195 帧。[mpv 0.41.0 的选项说明](https://github.com/mpv-player/mpv/blob/v0.41.0/DOCS/man/options.rst)明确不建议把这一队列与硬件解码合用。未将该实验配置用于测试包或用户设置。

两批 16 和 18 次试验的校准后结果见 `meter-pilot11-corrected-16.json` 和 `meter-timing11-corrected-18.json`。它们是相同应用模块和媒体库的定向实验，独立计时改动没有进入产品源码。

### 最小化状态和连续切换

在非活动测试应用内尝试真实最小化，两个激活策略和后台启动均报告 `isMiniaturized=false`。因此另用进程内窗口替身投递最小化和恢复通知，分别验证普通与平滑模式的自动推进和取消，共 4 项通过。这里仅验证应用对这些状态的响应，没有操作真实 Dock。结果见 `presentation-miniModel11/summary.json`。

两种模式各走 21 个检查点，依次验证暂停后跳转、纯音频开关、平滑切换 20 次、切换不同帧率视频、独立的 AAC 音轨、切回视频、隐藏恢复 12 次、截图及停止。停止时普通与平滑两组累计离屏绘制分别为 293、602 次，均与交换数相同。暂停、纯音频和停止的稳定阶段没有新增离屏绘制或节拍。见 `presentation-transition11/summary.json`。

另用 60 秒本地 HEVC 逐项检查 11 次后台操作。每次在进程时间第 12 至 32 秒盖住播放窗口。在 13.5 至 30.8 秒的检查区间，每次都确认窗口完全不可见。四次截图在普通播放、暂停后跳转、平滑播放、平滑暂停后跳转时分别约为 40、26、85、20 ms，均得到非空的 3840 × 2160 图像。弹幕开关、纯音频切换、暂停、跳转和恢复也符合预期。离屏绘制和交换累计各 15,898 次，其中 11,946 次由刷新节拍驱动，3,952 次按普通帧处理。原始持续可见判定均为失败。见 `presentation-run11/action-audit-11.json` 和 `offscreen-audit-57.json`。

### 更新通知和确认呈现

用 4 个独立可测试 Release 进程重复[同进程通知开关对照](#普通帧就绪到进入渲染的等待)。每 5 秒交替启用与停用额外通知，普通显示链路始终保留。只统计帧标志为单独 `PRESENT`、唤醒门槛有效、通知时间有效、调用成功的样本。4 个进程共 16 对时段全部满足每段至少 210 个样本的要求。

| 从通知到进入 render | 关闭额外通知 | 启用额外通知 |
| --- | ---: | ---: |
| 合格样本总数 | 4,611 | 4,605 |
| 中位数 | 3.974 ms | 0.082 ms |
| P95 | 8.844 ms | 0.162 ms |
| P99 | 9.906 ms | 0.272 ms |
| 等待不短于 8.3333 ms 的次数 | 452 | 0 |

百分位数先在每个进程内统计，再对四个进程取中位数。未计解码、GPU 完成、系统合成或屏幕刷新延迟。4 个进程预热后分别有 0、1、1、0 帧 VO 丢帧，均达到连续可见门槛。计时副本见 `wake-epochs11/`，数据见 `presentation-run11/epoch-verified-4.json`。

另在 8 次 60 秒 4K60 对照中，分别测时间轴修复版与本轮的独立程序和测试探针。普通模式持续可见时，两版本的隔离应用分别有 1 和 0 帧 VO 丢帧，测量探针均为 0，4 次解码丢帧均为 0。本轮隔离应用记录到 5,656 次有有效时间戳的弹幕呈现，另有 33 次无法确认实际呈现。

同一进程内的窗口控制完全遮挡时，间歇弹幕在第 17 至 36 秒间的 GPU 提交从 1,973 次降为 0，媒体时钟仍推进 19 秒。本轮解除遮挡后第 40 至 57 秒有 1,873 次带有效时间戳的呈现。旧版遮挡时还可能给出连续播放通过，本轮两次刻意遮挡都保留原始失败。还不能仅从播放窗口没有新绘制就认定 GPU 空闲。见 `presentation-run11/comparisons-8.json`。

另做 32 次可见实验，单独调整调度提前量、音频队列、硬解线程数和低延迟选项。仅 5 条达到原始质量门槛，且都是 HEVC。提前量为 9 ms 的 4K60 2 倍速，HEVC 一次为 0 帧丢失，同条件 H.264 仍丢 573 帧。增加提前量还会改变准备绘图相对目标时间的关系，不能只以个别样本判断。见 `presentation-run11/meter-lead11-corrected-32.json`。

再用包内 FFmpeg 直接做 16 次 VideoToolbox 解码，关闭音频、字幕和显示，以 `wrapped_avframe` 输出到空目标，核对每次完整解码的帧数和输出硬件格式。4K60 输入各试 7 次不同线程配置，H.264 为 115.07 至 130.09 帧/秒，HEVC 为 120.03 至 131.77 帧/秒。4K120 两个输入各跑一次，分别是 112.84 和 124.00 帧/秒。该路径仍有解封装和 FFmpeg 调度成本，不是硬件的理论上限。无需显示时，个别素材也不能稳定满足 120 帧/秒。见 `decode-alone11/series.json`。

### 后台绘制实验和第一帧反例

根据前述 GPU 观测，在独立 C 桥副本比较两种完全不可见时的处理。对照继续绘制每一帧。候选先实际画两帧，随后在帧标志符合条件且没有截图请求时，用 [mpv 的跳过绘制接口](https://github.com/mpv-player/mpv/blob/v0.41.0/include/mpv/render.h)继续服务媒体时序。按 API 约定仍需回报交换。实验另记实际小目标绘制与跳过次数，不将跳过算入可见帧。以下为第 1 至第 8 秒间的各组中位数。每组按轮次交替起始顺序。16 对均满足窗口、系统显示和采样条件。

| 4K60 条件 | 对数 | 进程 CPU | 整机 GPU 忙时 | 片尾偏差，秒 |
| --- | ---: | ---: | ---: | ---: |
| 普通，隐藏视图 | 3 | 38.22% → 16.52% | 49.62% → 4.21% | +0.078 → +0.133 |
| 普通，遮挡窗口 | 3 | 38.60% → 16.71% | 46.31% → 0.50% | +0.027 → +0.107 |
| 平滑，隐藏视图 | 3 | 41.36% → 17.16% | 48.39% → 2.00% | +0.117 → +0.117 |
| 平滑，遮挡窗口 | 3 | 40.37% → 16.58% | 46.43% → 0.86% | +0.015 → +0.009 |

另外 4 对是 720p24 和 720p120 各两对。跳过后进程 CPU 中位数分别是 11.67% 和 21.68%。平滑模式 4K60 遮挡时 VO 丢帧中位数由 17 增至 24，并未减少。所有刻意遮挡试验原始连续可见判定都为失败。数据见 `presentation-run11/duty-calibrated-32.json`。

色标实验另外记录恢复后实际进入 CA 绘制的第一帧中心像素。读回像素会产生额外代价，因此与性能计时分开。常规窗口分别检查播放、暂停、暂停后跳转和逐帧。32 次中 29 次取得完整的色标与首帧证据，3 次未能观察到可见窗口。后者在新的进程复测，3 次都补齐。另见两个暂停后恢复样本等了约 252、264 ms 才取得新绘制，接近兜底周期。见 `background-meter11/emission-35.json`。

**同尺寸恢复时第一次绘制可能仍为旧画面。** 将屏幕绘制目标也设成 160 × 90，以便恢复时不触发尺寸变化。24、60 fps，普通与平滑、继续播放与静止/跳转/逐帧共 16 次。稍后采到的 48 张窗口图全都正确，但只在 14 次中取得了正确的首帧。两次平滑不停播的首帧都是隐藏前的蓝色，媒体已走到绿色片段。其中 24 fps 试验在跳过 451 个节拍后，第 1,110 次实际绘制仍为蓝色，第 1,111 次才变成绿色。这是内容错位的直接证据。对应的真实小 FBO 对照首轮有一次未观察到窗口恢复，保留记录。另 8 次完整对照恢复的首帧全部为绿色。见 `presentation-tiny11/frame-confirmation-16.json` 和 `control-frame-8.json`。

普通标志读取无法在库外精确确认仍帧，连续两次检查也不能代替库内对当前待消费帧的检查。仅靠这个实验方案还会留下旧插值队列。该副本未进入应用。

### 同步方式和提前量复验

在同一测试机上关闭插值、保留 VideoToolbox 硬解和间歇弹幕，依次用 H.264 和 HEVC 的 4K60 两倍速、4K120 一倍速做交替对照。每对在两个独立进程中播放同一段 18 秒素材。除目标设置，其余参数不变。对照只用于诊断，没有变更用户的默认选项。

比较 `video-sync=audio` 与 `display-vdrop` 的 8 对均持续可见并抵达真实 EOF。预热后前者的 VO 丢帧为 1 至 136 帧，后者为 584 至 1,365 帧，每一对都变差。按媒体时间 5.1 至 15.9 秒间的记录，只数没有重复或重绘标志的待呈现帧，后者约每秒 11.9 至 23.3 帧。解码丢帧两组均为 0。见 `presentation-run11/comparative-vdrop11-16.json`。

另做 16 对调度提前量交替对照。5 个进程不满足持续可见条件，因此保留原记录并将所涉 3 对排除在成对统计之外。其余 13 对中，提前量为 0 和 9 ms 时，分别有 3 和 10 次通过原画质门槛。4K60 的 7 对里，9 ms 条件下 6 次通过，另外 1 次有 1 帧 VO 丢帧。4K120 存在相反结果，HEVC 有一对从丢 4 帧变成 64 帧，H.264 有一对从 26 帧变成 182 帧。加上此前 4K60 H.264 提前 9 ms 仍有严重丢帧的反例，不能把这个数值当作稳定修复。见 `meter-ahead11-corrected-32.json` 与 `comparative-ahead11-32.json`。

## 2026-12-27 后台开销与首帧修复

### 新旧媒体库和恢复时序

播放器在持续不可见、同一段视频正常推进时，先往小目标实际绘制两次。随后只对当前到期、无截图和未结交换的候选帧尝试省去绘制。自带的 libmpv 在持有帧锁时再检查正在使用的输出、当前帧和待消费帧。静止、重绘、节奏不一致、暂停、待重置或重新配置的帧不走这个分支。下一次真正绘制前清空插值和输出缓存。旧库没有可选入口时继续绘制小目标。未改变用户选择的同步、插值、倍速、硬解或弹幕设置。

普通帧消费后立即回报，按刷新节拍消费的帧留到下一个节拍或停止时排空。窗口绘制、真实离屏绘制和省去绘制的帧分别计数，后两类各自核对交换。暂停后时钟已停，窗口恢复时允许立即处理排队帧。过期的恢复请求会被拒绝，真绘制失败后保留重画请求。字段和复核方法见[开发说明](Development.md)。

从校验过的 mpv 0.41.0 归档重新应用六份补丁，补齐可选接口的声明后连续两次干净构建，arm64 库和元数据逐字节一致。打包前库的 SHA-256 为 `cfaa2a3687ac0ecde66df1cb06bc1e5ebac985b91e8bbee5b78148cd418d48b4`。与上一版相比，保留原 108 个导出，仅增加 `manping_mpv_consume_hidden_v1`。其余 43 个动态库的输入、FFmpeg、先前五份补丁和构建选项未变。见 `checks/repeat-energy/summary.json`。

另在独立 CGL 上下文运行 7 次 160 × 90 的同尺寸试验，输入为无音频的本地 Y4M。24、60 fps 分别使用平滑模式做三组对照。第 31 至 150 帧使用直接跳过接口时，恢复后第 151 帧都是旧的蓝色，第 152 帧才为绿色。改用新库扩展后，两组实际跳过 120 帧，恢复首帧均为绿色。换成旧库后 120 次都回退真实离屏绘制，两组恢复首帧都正确。普通 60 fps 另测一次也正确。CGL 与回调测试都以 `-Wall -Wextra -Werror` 编译，仅忽略平台 OpenGL 弃用诊断。源码、各次输出及旧库在本机 `checks/hidden-writer/`、`checks/hidden-prototype/` 和 `checks/mpv-before-energy/`。

### 测试包的身份

本机目录为 `.build/polish/delivery12/`。隔离副本移除 URL 注册并使用独立标识，主程序与交付包的 UUID 均为 `896219DE-2ACF-3A20-8381-7FD632BA0BBF`，28 个 `__TEXT` 区段逐项一致。下文另外标明使用可测试模块的探针。

| 文件 | SHA-256 |
| --- | --- |
| 满屏-arm64-本地测试.zip | `bce73122985b74baf7c28f1e8f4ac8b13c9cb37bbf87f8ad90e1423f9d232c93` |
| 满屏.app 主程序 | `ef408aef16b8f78bbed2d35b7d5665d6b0cf50171f28c17df2d24a03e4b5a078` |
| 隔离测试副本主程序 | `3a53fe2908f2b4a76c35cb7aeba50cdd07518c7493d2576ab09e90656421ab3e` |
| 签名后的 libmpv.2.dylib | `87252832e1fe6250cfe1842f890c28287a06f7df21b242ce51083002fd51d644` |

压缩包 51,883,752 字节。344 个 ZIP 条目均有 UTF-8 标志，CRC 正常，解压后 281 个文件的内容及可执行权限一致。46 个 Mach-O 文件的签名、arm64 架构、最低系统版本和依赖闭包均通过检查。相对前次构建，仅两个二进制文件不同，即主程序和 libmpv。资源目录另有更新，含锁文件、构建清单、许可说明及重新生成的图标资源。未更改图标源文件。见 `checks/flow12-mach.log`、`checks/verified-flow12-zip.log` 和 `checks/flow12-resource-comparison.json`。

### 逐帧恢复与暂停后等待

先用链接相同 Release 可测试模块的程序检查窗口，不加像素读回。显式隐藏和完全遮挡，分别配普通、平滑、继续播放和暂停跳转，8 次都得到蓝、绿、红三张预期画面。另编译仅增加读回的 C 桥副本，记录每次超过 190 ms 绘制间隔之后的实际窗口绘制序号和中心像素。恢复帧必须正好是隐藏结束前序号加一、像素正确且没有 GL 错误。稍后按测试进程 PID、窗口号核对三张系统窗口图。读回额外增加开销，该轮不用于连续播放性能结论。

| 场景 | 首帧正确 | 窗口图正确 | 实际离屏绘制 | 跳过绘制 | 请求至首次绘制取样中位数 | 最长 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 常规窗口，30 fps | 16 / 16 | 48 / 48 | 101 | 3,182 | 26.360 ms | 45.614 ms |
| 160 × 90，24 / 60 fps | 16 / 16 | 48 / 48 | 42 | 3,798 | 2.972 ms | 17.645 ms |

时长以解除隐藏或移除遮挡的操作时刻为起点，终点在第一次实际绘制后取样，未测系统合成和显示器扫描。常规窗口的计时包含 AppKit 重新判定遮挡的时间。两类交换数分别与真实离屏绘制和跳过数相等，离屏处理失败为 0。两组各有 12 个暂停样本，含暂停后原地恢复、跳转和逐帧。160 × 90 暂停组的中位数 2.450 ms，最长 8.522 ms。前述直接跳过的实验副本在相同 12 个暂停条件中有 3 次等待超过 100 ms，最长 253.878 ms。样本量不足以推断所有机器的尾延迟。

普通窗口测量见 `presentation-colors12/marker-report.json`，带首帧读回的记录见 `visual-meter12/frame-confirmation-32.json`。

### 缺少扩展时的兼容性

对私有测量副本仅替换上一轮同版本的已签名 libmpv 并重新签名，核对主程序 28 个 `__TEXT` 区段和 UUID 一致。8 个 160 × 90 窗口的恢复首帧与 24 张窗口图全部正确。实际离屏绘制 2,408 次，回报交换 2,408 次，跳过和离屏失败都为 0。见 `visual-compat12/identity.json`、`text.json` 和 `frame-confirmation-8.json`。该结果仅覆盖缺少可选符号的这份库，其他自定义版本的兼容性仍需分别验证。

### 暂停后立即截图的两个反例

将窗口完全盖住后，先在播放中截取蓝色段，再在当前帧或暂停后的绿色段截图。初版测试在恢复时要求 `presentationExpected` 成立，这个值在主动暂停时按照定义为假。初版 16 次有 10 次卡在该检查，另有起始窗口不可见 3 次、窗口动画切换期间绘制超限 2 次和绿色截图超时 1 次。第二版在恢复时改查窗口、视图、曝光与真实新增绘制，16 次中 9 次完整通过，仍有 2 次初始曝光不成立、3 次过渡绘制超限、1 次未能验证恢复以及 1 次绿色截图超时。未从这些不完整的试验推断表现稳定。

专门重测平滑模式下暂停、前进一帧并立即截图的路径。在可见与被遮挡的窗口都复现了约 2 秒后返回空图的问题。测量版 C 桥在失败时观察到带 `REPEAT | BLOCK_VSYNC` 的帧，随后是新的一帧 `BLOCK_VSYNC`。窗口成功绘制并逐次回报交换，队列已经空了，早先的请求仍在等图。普通模式另外三次在屏幕绘制后、原生读回前来了新帧，C 桥拒绝读回时请求直接失败。该批 79 次中 12 次超时、3 次读回失败，延后 410 ms 再截的对照 36 次都成功。每个进程最多取 36 次，遇到 3 次空图提前结束。记录见 `step-first12/series.json`。

为检查内容，在 1,280 × 720 图像中央使用逐帧变化的小色块，蓝、绿、红、黄依次循环。解码核对输入中的相邻帧颜色不同。对每次请求同时核对立即截图、490 ms 后同一位置的截图和实际播放位置。先前单色段的非空检查无法发现相邻帧的误差。

- 8 个进程中每个最多做 16 次，空图达 4 次即停止该进程。104 次即时截取共 88 次正确、15 次超时和 1 次颜色错误。104 次延迟参考均与实际媒体位置匹配，前后读取的引擎位置保持一致。
- 未加入 C 计时的可见窗口，平滑 60 fps，仅播放、暂停、确认引擎暂停、立即截图，8 次中有 4 次超时。此处没有使用逐帧命令。
- 普通模式下的一次暂停用例，媒体时间为 5.9333 秒。截图 9.6 ms 后就返回，但色块仍为上一帧的黄色。同一位置的参考图及输入中该帧均为蓝色。

两类实验均使用本地合成片、测试窗口和播放器本身的原生截图功能。记录见 `presentation-shield12/`、`presentation-shieldB12/`、`adjacent-centre/series.json`、`step-marker12/series.json` 和 `checks/step-12-initial.json`。提前终止策略用于定位问题，比例不能用来估计日常截图的失败率。

### 换源后的首次绘制

在第一条视频的蓝色段隐藏，待后台已有跳过记录后，改播同尺寸、不同帧率的视频，起点设在绿色段。16 项中有 13 项同时取得正确的实际首帧和三张窗口图。两项在发出逐帧命令后未见媒体时间推进，另一次从 24 fps 切至 60 fps 并保持暂停，第一帧仍蓝，约 219 ms 后才绿。此时稍晚截取的窗口图全部正确。见 `visual-swap12/frame-confirmation-16.json`。

另在同一桥副本记录渲染标志和 mpv 事件。确认第二次 `FILE_LOADED`、`time-pos=12.3`、时长与暂停状态后约 21 ms 即恢复窗口，4 次都在 `flags=0` 且没有新通知时重画了旧画面。随后 8 至 206 ms 才得到绿色。四次 `PLAYBACK_RESTART` 事件都晚于旧画面。mpv 在启动跳转后、解码前即可返回请求的时间，不能用该值证明图像就绪。

两次在 `PLAYBACK_RESTART` 前发出的逐帧命令均未让 12.3 秒的时间继续前进。另两次命令晚于该事件，实际位置都前进了 1/60 秒。最后一个对照的窗口后来不可见，只有帧位置和 GL 证据，不能算作窗口图通过。见 `visual-swapExtra12/timing-8.json`。

## 2026-12-27 暂停截图和换源重绘

### 时机和画面归属

原生读回区分三种结果。已取得像素才交付图片，发生真正的渲染或读回错误则失败，此刻有新帧要显示时保留原请求。捆绑媒体库通过可选的 `manping_mpv_render_current_v1` 在帧锁内复核，仅读取已成为当前图像的帧。它不取走待呈现帧，也不产生额外交换。没有该接口的外部库沿用公开帧标志复核，在复核与绘制之间没有同样的锁内保证。

暂停截图与播放中的截图分开排队。切入暂停以及实际绘制有待呈现帧之后，给输出端留出 16 ms 提交后续帧。请求的前 160 ms 内，若引擎可以给出有效时间，则进一步匹配当前图像的时间戳。时间轴映射、音频主导的时钟或稀疏视频可能不同步，之后放弃这个时间提示。只有仍待处理的请求才在原有 2 秒期限内复查，恢复播放、跳转、换源和视图撤下都会撤销失效请求。静止截图保持视频的显示尺寸及原有长边上限。

重新载入时，按播放代次和加载事件跟踪状态。等待新内容期间禁止直接重画上一片源的保留图像。匹配的加载钩子放行真实新帧参与呈现，等到 `FILE_LOADED` 后的同代 `PLAYBACK_RESTART` 再放行无新帧的重绘。这样启动过程可以先服务输出端，避免让第一帧等待一个依赖它自身被处理的事件。逐帧测试取启动完成后的真实媒体位置作为步进基准。快速重显测试仍在加载完成、位置可读后约 21 ms 发出请求，不等启动完成。

两次干净构建的媒体库和元数据逐字节相同，较上轮保留 109 个导出，增加当前帧读回接口。见 `checks/repeat-capture/summary.json`。在隔离的 CGL 上下文里，已核对真实库的相邻颜色帧及忙时不能抢走待呈现帧的条件。50 项定向 Swift 测试、严格 C 编译和离屏回调夹具均通过。记录在本机 `checks/paused-writer/` 和 `checks/paused-prototype/`。

### 换源修复版的打包复核

本地测试包位于 `.build/polish/delivery13/`。本轮对照用的独立应用仍只更换标识并取消 URL 注册。两个主程序的 UUID 均为 `7351C693-DD92-3939-9182-0DE657A5BCE2`，28 个 `__TEXT` 区段一致。链接可测试模块、增加计时或读取像素的实验另列。

| 文件 | SHA-256 |
| --- | --- |
| 满屏-arm64-本地测试.zip | `d211ebaec639a952aa65b49efb4f66f64f2231746e7005433a6f033074a33896` |
| 满屏.app 主程序 | `0d352df335726a44e50296829f5eb6e3d165f67b1cb46563b716663fbb61981c` |
| 隔离副本主程序 | `8aaaa2d8a3990b321640716f5cce8c1a8bf671167264360d3601638ec79bd5ac` |
| 签名后的 libmpv.2.dylib | `76b717a48d5923a2d34840c3cfe6034282d27f9345ced2d36a9f290287d6db4d` |
| 签名前的 libmpv.2.dylib | `a8f32ad22ef274abd2041b5d61d3bbf25481cc6807c9cbb9a0f90e80b87db88c` |

ZIP 大小为 51,892,293 字节，344 个条目均有 UTF-8 标记。解压后 281 个文件的内容和可执行权限与原包一致。46 个 Mach-O 文件均支持 arm64，通过了依赖闭包、最低系统版本、签名和哈希核对。相对上一个本地包，变化的二进制是主程序和 libmpv。

### 暂停后相邻帧验证

复用上一轮中间有逐帧变色色块的两条 1,280 × 720 本地视频。24、60 fps 分别测试普通和平滑播放，与完全遮挡和可见窗口交叉。每种情形测试播放后暂停和暂停后步进，组成 16 组，每组 16 次。前 8 组的 Swift 探针源文件与上轮哈希一致。两组在独立 C 桥副本记录时刻，其余 14 组没有插入计时代码。所有进程均链接本轮的可测试 Release 模块及包内媒体库。

| 操作 | 位置和颜色正确 | 耗时中位数 | P95 | 最长 |
| --- | ---: | ---: | ---: | ---: |
| 确认暂停后立即截图 | 128 / 128 | 39.529 ms | 54.002 ms | 56.237 ms |
| 暂停时逐帧后立即截图 | 128 / 128 | 25.753 ms | 46.017 ms | 47.823 ms |
| 两组汇总 | 256 / 256 | 34.858 ms | 52.404 ms | 56.237 ms |

耗时从调用 `captureFrame()` 到内存图像返回，不含按键、文件写入或 490 ms 后另取的参考图。P95 按从小到大排列后取第 95 百分位向上取整的位置。每张即时截图和参考图都必须保持原视频尺寸。比较中心区域，三通道最大差不超过 10 级，并用真实引擎位置和输入色块顺序独立核对。两次取图之间引擎位置保持不变，128 次逐帧均观察到相邻颜色改变。所有窗口可见性均匹配测试条件。覆盖的是这两条标准时间轴的素材，不保证所有直播或非标准时间轴都能按帧定位。记录见 `step-marker13/series.json`、`step-markermore13/series.json` 和 `checks/marker-verification13.json`。

### 暂停状态下跳转和换源

在可见或被其它窗口完全盖住的播放窗口里，分别用取消、逐帧、跳转、恢复、隐藏、纯音频及换源中断已提交的截图，再同时取 4 张截图并单独取 1 张参考图。52 次在途操作都没有返回旧图。后续 51 组成功，另 1 组在平滑播放 24 fps 视频时跳转至 6 秒，四张和参考图都没能取得。该组在跳转后约 4.7 秒结束。增加桥接计时后复跑 6 轮，84 组全部成功，其中有 81 个请求确实与中断重叠。两次运行采用同样的 2 秒单次期限。不能用后者的结果排除首次的失败。

为区分显示延迟和截图取样，在同一组本地短片上做 64 次单独的暂停跳转，分别用 24 fps 普通和平滑模式各 32 次。独立的测试版媒体库在内部记录排队、绘制与超时。目标图像进入输出队列后，到首次以相同 PTS 进入绘制路径的耗时如下。过期交接包括目标帧和补绘，在此期间没有实际绘制，不能直接当作用户看到的丢帧。64 组后续取图都正确。

| 播放方式 | 排队至绘制中位数 | P95 | 最长 | 超时交接次数 |
| --- | ---: | ---: | ---: | ---: |
| 普通 | 162.319 ms | 249.803 ms | 256.177 ms | 23 |
| 平滑 | 127.232 ms | 227.333 ms | 238.495 ms | 28 |

这项计时不含视频解码、像素绘制和显示器扫描。采样代码可能影响调度。首次实验的超时记录点位于旧帧释放后，已停止并整批排除。上表的独立副本先记录再释放，见 `cancellations-fixed13/queue-flow.json` 的逐项记录。中位数取排序后中间两项的均值，P95 取向上取整的第 31 项。

在无窗口的 CGL 环境下复现了这类停滞。用包内未插桩的库从蓝色第 0 帧跳到绿色第 7 帧，交替色块为 1,280 × 720、60 fps。让宿主在提交后暂停处理绘制 0、240 或 590 ms。普通和平滑播放在前两种条件下均读到了正确的绿色帧。590 ms 时，两种模式都显示媒体位置已到 0.116667 秒，连续 124 次取图仍返回忙。用附加探针的库复查，目标帧和随后重绘都因等待超过 200 ms 而进入当前帧缓存，尚未完成实际渲染器重置。画面有效但当前帧接口出于安全拒绝了读取。此实验确认了一种可行的故障路径，未取得最早那次失败时的锁内记录。汇总见 `checks/paused-seek-control13.json`。

同尺寸隐藏后恢复的首帧另测了 16 次，全部正确。换源时在观察到加载后等待约 21 ms 就恢复画面，8 次首帧均为新片的绿色。其中 3 次平滑播放在仍隐藏时有待处理的同步帧，却没有可用的刷新时机。首次观察到该标志到客户端读到重启事件分别为 211.61、211.63 和 212.73 ms。这段时间在恢复操作之前，不能把它计作恢复后的绘制耗时。记录见 `checks/startup-swapExtra-13.json`。

最后，在未改动桥接和媒体库的 Release 探针中，暂停时单次跳转后立即取图，普通和平滑各 16 次都正确，中位数分别为 178.39 和 177.35 ms。间隔约 24 ms 连续跳两次再截图，普通有 1/16、平滑有 5/16 截到了中间位置。额外记录帧锁内部状态的 32 次中有 7 次出现同样的问题。最终时间和稍后的参考图在全部案例中均指向第二次跳转。记录见 `seek-basic13/report.json` 和 `seek-extra13/report.json`。

## 2026-12-27 暂停跳转和连续截图

### 绘制与截图的时序

原先处于暂停状态时，播放器主要靠 250 ms 的兜底检查发现新图，视频输出却只等约 200 ms。现在对可读且仍附着的暂停画面订阅已有的更新通知。收到通知后，绘制前会再次核对窗口、播放状态和未处理的更新。没有重新开启显示刷新时钟。显式隐藏且暂停的播放器在换源启动时可以单独处理一次真正的同步首帧，不能用该机会提前消费播放中的同步帧。

如果宿主长时间没有响应，捆绑的 libmpv 会把未及时处理、已经移入当前缓存的有效目标帧标为需要重绘。通过跳转时保留的帧编号边界排除旧图。正常绘制继续负责重置和交换。应用不直接清除重置标志，也不通过继续播放或多走一帧来解除等待。

暂停时的一次截图从准备开始共用 2 秒期限。私有只读属性 `manping-capture-ready-v1` 同时检查排队跳转、播放重启、步进和视频帧交接。仅在请求等待时异步复查，原先的请求在跳转、换源、继续播放或隐藏时撤销。旧库保留公开 `seeking` 检查，无法提供对尚在排队的连续跳转的相同保证。

### 包和定向验证

macOS 27.2.1，Apple M1 Max。以锁定的依赖两次干净构建，媒体库和构建记录逐字节相同。新旧库导出的 110 个符号完全相同，六个补丁中只更新了 `mpv-0.41.0-hidden-frames.patch`。本轮的本地临时签名包要求 Apple Silicon 和 macOS 27.0 或更高版本，不含测试探针。

| 产物 | SHA-256 |
| --- | --- |
| 满屏-arm64-本地测试.zip | `dc768c7ad9c6ab9aff95254aad9f21a840c955c798d17366901ded4b85438b98` |
| 满屏.app 主程序 | `2a15b6287451f6797c2b2f7f9401d69a15d63ddcc4a7a9e36bc24ad4cc469f49` |
| 隔离性能副本主程序 | `28dc1ddddd5949b09b29d3b93c76314598bf3d3d012e0323b0e43909d24fc2f5` |
| 包内 libmpv.2.dylib | `73523ff87230dfebaa3b7599f4884d8ee08feda8ff1f06544750a31296e04ed3` |
| 签名前 libmpv.2.dylib | `1a48471f98f99f731d81eda6b74345ca4ef7e9bcedbe9133b7986641ff0ca6dd` |

压缩包 51,896,972 字节，344 个条目都标有 UTF-8，解压后 281 个文件的内容和可执行权限一致。46 个 Mach-O 均通过架构、签名、最低系统及依赖闭包检查。相对上轮，只有主程序和 libmpv 两个二进制发生变化。隔离性能副本与本地包的主程序 UUID 均为 `110808E2-0B97-3F66-A3C0-B0EB4E97F987`，28 个 `__TEXT` 区段逐项相同。用可测试应用模块、临时桥接计时或像素采样取得的结果另列。包内实际运行检查确认在加载的应用媒体库和 FFmpeg 依赖里没有外部安装的动态库，播放使用 VideoToolbox。

以相同的本地 CGL 操作对照旧库和新库。故意延迟服务绘制 590 ms 后，旧库普通和平滑模式各连续 124 次读取仍忙。新库在没有新排队帧、仍有重绘请求时，各正常绘制一次，首次读取就得到所需的绿色第 7 帧。恢复处理到读回结果分别用时 12.0 和 10.8 ms，均不含故意阻塞的 590 ms。另做 32 次连续跳转和 32 次逐帧，位置和颜色都正确。复验记录在 `checks/seek-writer/`、`checks/repeat-seek/summary.json` 和 `checks/seek-prototype/`。

### 连续跳转与迟到帧

在同一台机器上使用与上一轮逐字节相同的 Swift 探针，在约 4 秒与 6 秒的不同色块之间往返。测试包的可测试 Release 模块和捆绑媒体库均来自本轮构建。每组都要求 16 个样本达到指定的窗口可见性，最终的位置、延后取得的参考图和输入片源的颜色顺序三者相符。

前一轮间隔约 24 ms 连跳后立即取图，普通与平滑合计 32 次中有 6 次误取中间帧。本轮初测的 64 次单跳和连跳全部正确，但其中两组的窗口被遮挡，不符合可见条件。保留 `seek-basic14/report.json` 的全部记录，其中最慢的一次为 634.95 ms。完整重跑四组后，可见条件全部成立，按相同的单跳或连跳方式比较如下。读数从最后一次提交跳转后调用截图开始，到内存结果返回，不含文件保存。各模式和操作单独统计。

| 24 fps 可见窗口 | 修复前正确 | 修复后正确 | 修复前中位数 | 修复后中位数 | 修复后最长 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 普通，单跳 | 16 / 16 | 16 / 16 | 178.39 ms | 43.75 ms | 79.57 ms |
| 平滑，单跳 | 16 / 16 | 16 / 16 | 177.35 ms | 45.49 ms | 83.71 ms |
| 普通，连跳 | 15 / 16 | 16 / 16 | 有错帧 | 43.34 ms | 72.31 ms |
| 平滑，连跳 | 11 / 16 | 16 / 16 | 有错帧 | 46.20 ms | 76.82 ms |

在另一个独立进程内记录帧锁时序。每次先逐帧，提交一次截图并快速跳转，待位置稳定后同时申请四张和另取一张参考图。两种模式各 32 组全部对色。43 个请求在跳转时仍在处理，均撤销，没有交付旧图。计时从目标帧放入视频输出队列开始，到同一 PTS 的帧进入渲染代码为止。与[上轮相同测量](#暂停状态下跳转和换源)一样，不含解码、实际 GPU 绘制、合成或屏幕扫描，不能等同于拖动至出画的时间。

| 24 fps 可见窗口 | 排队至绘制中位数 | P95 | 最长 | 超时交接次数 |
| --- | ---: | ---: | ---: | ---: |
| 普通 | 0.122 ms | 0.273 ms | 0.300 ms | 0 |
| 平滑 | 0.117 ms | 0.378 ms | 0.382 ms | 0 |

另一组锁内记录覆盖间隔 24 ms 的连续跳转，32 次全部正确。记录见 `seek-clean14/`、`cancellations-jump14/` 和 `seek-extra14/`。

### 受控停顿与恢复

在单独的窗口测试副本中暂时不向应用报告渲染更新及待处理帧。底层解码和交接仍正常运行。比较普通与平滑的可见 24 fps、被完全遮挡的 60 fps。下表每个区间均含故意等待时间。检查了源色块、引擎最终时刻、迟到后的独立参考图、实际绘制及交换计数。发生停顿时每次都有目标帧交接过期，短暂停顿后不应持续拒绝截图。超过时限时不得交付旧图。

| 模拟停顿 | 首次请求 | 调用耗时范围 | 后续取图正确 | 绘制 / 交换 |
| --- | --- | ---: | ---: | ---: |
| 无 | 8 次正确 | 41.31–159.24 ms | 8 / 8 | 16 / 16 |
| 590 ms | 8 次正确 | 598.24–650.49 ms | 8 / 8 | 8 / 8 |
| 740 ms | 4 次正确 | 751.49–806.58 ms | 4 / 4 | 4 / 4 |
| 950 ms | 4 次正确 | 994.50–1,012.89 ms | 4 / 4 | 4 / 4 |
| 2,460 ms | 8 次按期返回空值 | 2,000.61–2,022.89 ms | 8 / 8 | 8 / 8 |

最后一组在时限后恢复了正常重绘。2 秒是请求期限，应用收到结果时仍受线程调度影响。测试没有延长超时，也没有把未返回图像计入成功截图。记录见 `seek-fault14/verification.json`。

### 连续拖动和暂停闲置

连续调用播放器的跳转入口，模拟拖动时位置快速变化。每轮依次提交 6 个位置。前 5 次各发起一张截图，间隔 8 至 31 ms 后被下一跳取代。最后一个位置同时请求 4 张图，约 540 ms 后再按播放器的实际位置和单独的参考图核对。普通和平滑模式分别在 24 fps 可见和 60 fps 被完全遮挡的窗口中测试。不涉及系统鼠标或真实拖放。

| 选项 | 轮数 | 撤销未完成请求 | 最慢撤销 | 最终四张都正确 | 最后一次请求至四张齐备，中位数 / P95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 精确跳转 | 40 | 200 / 200 | 2.08 ms | 40 / 40 | 76.28 / 209.17 ms |
| 关键帧跳转 | 40 | 200 / 200 | 4.21 ms | 40 / 40 | 38.30 / 45.25 ms |

精确跳转在这些对齐视频帧的目标上都落到了指定位置。关键帧模式的落点与请求相差 0.747 至 0.855 秒，四张图都必须匹配实际到达的帧。两种选项的画面位置不同，不能只据耗时判定哪一个更好。没有改变默认设置。

在另一个统计桥接事件的副本中，逐项检查暂停、跳转、逐帧、显式隐藏和恢复。每次先等待 1.23 秒稳定，再观察约 3.65 秒。20 个区间累计 73.46 秒，播放位置不动，未出现新的帧通知、视频绘制或交换。显式隐藏时截图被拒绝，恢复后能取得正确画面。这是静止窗口的局部检查，没有测量整机功耗。记录见 `seek-drag14/`、`seek-calm14/` 及 `checks/quick-drag14.json`。

### 暂停、逐帧、撤销和换源复验

扩展单次跳转与两次连续跳转的试验，将 24、60 fps 与普通、平滑、窗口可见和被完全遮挡交叉。每种组合 16 次，含上文 64 个满足可见条件的样本。用同一批视频另行复测播放后暂停和暂停时逐帧。每张即时图与独立延迟取图检查尺寸、实际播放位置和中心色块。下表均为调用截图到图像返回的实际经过的时间，不含按键、拖动和落盘。

| 操作 | 图像正确 | 中位数 | P95 | 最长 |
| --- | ---: | ---: | ---: | ---: |
| 跳转一次 | 128 / 128 | 50.269 ms | 150.996 ms | 167.303 ms |
| 跳转两次 | 128 / 128 | 53.687 ms | 141.351 ms | 259.740 ms |
| 播放后暂停 | 128 / 128 | 28.069 ms | 36.005 ms | 39.079 ms |
| 暂停后前进一步 | 128 / 128 | 5.296 ms | 14.270 ms | 150.288 ms |

暂停和逐帧两类的合计中位数从上轮的 34.858 降至 21.225 ms，P95 从 52.404 降至 35.550 ms。最大值从 56.237 升至 150.288 ms。两个超过 80 ms 的样本均来自 24 fps 的平滑逐帧，可见和完全遮挡时分别为 132.904 和 150.288 ms，实际位置及图像都正确。这些离散的慢样本仍值得关注。各组结果见 `checks/seeking-14.json` 和 `checks/marker-verification14.json`。

另测试主动取消、再走一帧、跳转、恢复播放、隐藏窗口、切到纯音频和换源共 56 次。40 个请求在中断时正在处理，全部撤销，最慢 4.307 ms。其它 16 个没有与中断重叠，不作为撤销证据。后续 56 组同时发出的 4 张图和另外取出的 1 张参考图都匹配播放位置。覆盖先前跳转后持续超时的操作顺序。记录见 `cancellations-settled14/report.json`。

### 旧版兼容和重复逐帧

将新截图探针的媒体库依次替换成三版已核对过哈希的旧库。每次仅在测试副本中替换并重新签名，主程序的 28 个 `__TEXT` 区段保持不变。每版各 64 次基础暂停、逐帧和延迟参考图检查均通过，共 192 次。包括两种内部取图或后台优化接口都缺失的情况、只有后台优化接口的情况，以及有两种接口但不支持最新排队检查的情况。旧库的兼容结果不适用于长时间停顿后恢复及连续跳转。

重新运行早期持续读回失败的六组 60 fps 短片测试。当前版本每组 36 张，共 216 张都读到了预期绿色，媒体时间每次前进 1/60 秒。最长截图用时 189.98 ms。其中 36 张是在步进后另等 410 ms 再截图的对照，其余均在观察到媒体时间前进后立即请求。先前版本有 15 次未取到画面，因连续失败提前停止，共尝试 79 次。色块保持绿色的片段能检查是否取到了画面，不能独立判断相邻帧归属，后者以逐帧变色的素材为准。见 `checks/step-comparison14.json`、`step-first14/` 和 `mark-fallback-v*-14/`。

### 首帧和片尾对照

同一尺寸的 16 个恢复样本和 16 个换源样本均在首次绘制得到正确颜色。前者从恢复操作到第一次绘制后取样的中位数和最长值为 4.62、16.56 ms，后者为 2.41、17.50 ms。另保留 8 次载入后仅等待约 21 ms 就恢复窗口的换源样本，8 次首帧都正确，中位数 1.08 ms，最长 69.46 ms。

其中三次平滑模式的隐藏暂停启动，在出现同步首帧标志后约 2.04 至 2.94 ms 完成小帧缓冲绘制，随后读到重启事件。按首次收到标志到客户端读到重启测量，上一轮三次分别为 211.61、211.63、212.73 ms，本轮为 80.81、20.29、73.64 ms。这段等待和恢复窗口后的实际绘制属于不同区间。见 `visual-meter14/`、`visual-swap14/`、`visual-swapExtra14/` 和 `checks/startup-swapExtra-14.json`。

18 秒 4K60 HEVC 文件的 9 次播放均到达真实片尾，结束时刻与按媒体时间推算的偏差不超过 0.16 秒。两次窗口持续可见均通过原画质门槛。其余 7 次因测试操作主动遮挡或隐藏窗口，不满足持续可见条件，保留原始失败。三次非持续可见试验同时记录到 5、6、8 次显示丢帧。解码丢帧均为 0。见 `presentation-run14/tail-verified-9.json` 和 `ends-9.json`。

## 2026-12-28 下载清理版复验

### 本地包

相对上一节的构建，只改动了下载协调器及其单元测试。两个版本使用相同的 libmpv 和 FFmpeg。打包后 46 个二进制文件中只有主程序的签名哈希改变。测试包为本地临时签名，未公证。运行要求为 Apple Silicon、macOS 27.0 或更高版本。

| 产物 | SHA-256 |
| --- | --- |
| 满屏-arm64-本地测试.zip | `4cce8719ab434de5d23940549a246f17d94cd065656640bc109a8fb43c7c37c5` |
| 主程序 | `d577965eb8a7b37d8d785eeac676970100c994395d8f3a4eff541e6cba551dfa` |
| 隔离的性能测试副本主程序 | `f8fdd6a3555934d10a74e3dcd3c03873700b502b1e5287f7d316f9da6bc91519` |
| 包内 libmpv.2.dylib | `73523ff87230dfebaa3b7599f4884d8ee08feda8ff1f06544750a31296e04ed3` |

压缩包 51,895,293 字节，344 个条目均有 UTF-8 标记。复核了 ZIP 数据完整性、解压后 281 个文件的内容及执行权限、动态库依赖、签名和最低系统版本。测试副本与交付包主程序的 UUID 均为 `24D43EF6-41D4-3B4A-8DC4-97DF50DE3599`，28 个 `__TEXT` 区段相同。文中单独注明的覆盖率构建、可测试应用模块及带事件计时的副本不属于交付 ZIP。

### 下载、附加导出与断点续传

覆盖率检查发现下载分轨完成后再写附加弹幕的异常路径缺少实测。用临时 SQLite、无账户的模拟元数据和本机回环文件服务，为 8 条队列记录真实执行写盘、合并、发布和恢复。媒体请求在测试入口只映射到本机回环。打开下载目录的选项仅在测试进程内关闭，不更改用户偏好。

原来在保存主视频后，弹幕请求失败或 XML 与已有文件同名，会跳过释放临时音视频分轨的操作。任务已经完成，仍保留接近一份成品大小的中间文件。现在仅在主文件确实发布成功，或恢复时核对了完成记录和实际成品后，才清理当前任务可以确认归属的工作文件。清理在后台执行，在本次任务让出队列位置前结束。附加失败仍保留警告，既有文件不被覆盖。

清理不会扫描其它任务或自动删除历史目录。遇到旧格式或不明确的目录、与输出目录相同的缓存目录、无法确认为本任务的常规文件时会保留相应材料。取消或发布失败时，应保留继续传输所需的分轨和记录。

用修复前后的同一份队列测试入口核对 Debug，再以本轮的 Release 可测试模块复查。两种配置都使用包内 FFmpeg。

| 本地场景 | 修复前的工作文件 | 修复后的工作文件 | 结果 |
| --- | ---: | ---: | --- |
| 视频已保存，弹幕请求失败 | 1,998,072 B | 0 B | 视频可用，提示附加导出失败 |
| 视频已保存，旁边存在同名 XML | 1,998,072 B | 0 B | 视频可用，原 XML 保留 |
| 同名 MP4 阻止发布 | 3,996,753 B | 3,996,753 B | 保留重试材料，移走冲突项再重试，无额外媒体请求 |

每轮的 8 项包括视频、音频、封面、弹幕和字幕五种内容。服务端共收到 4 个视频、5 个音频和 1 个封面请求。核对全部完成记录及文件哈希。逐轨核对合并出的音视频有效载荷，音频和封面另做逐字节比较。检查了 SRT 的顺序和时间戳、弹幕 XML 的内容与冲突保护。

另在视频下载中途取消一次、音频下载中途取消全部任务一次。Debug 在第 262,144 和第 8,192 字节恢复，Release 在第 262,144 和第 7,168 字节恢复。回环服务核对了范围及验证标记，没有重下已经完成的视频轨。两份额外放入工作目录的说明文件都原样保留，两个成品经逐轨校验。随后模拟一个上次已完成但状态未写入的任务，重新打开记录后无须传输。每个配置分别验证了 10 个成品。结果见 `flow14-coverage/probe-download/download-run-1/verified.json`、`checks/download-published15/`、`checks/download-release15/` 和 `checks/download-early15.json`。测试没有使用账号、跨卷设备或真实用户下载。

### 持续跳过与迟到帧的离线验证

用[可复现的 CGL 测试](Development.md#隐藏恢复第一帧和暂停跳转)比较三个本地签名包。所有输入均为临时生成的纯色色块，只读测试进程自己的像素。在 24 和 60 fps 平滑模式、60 fps 普通模式中，核对了不匹配的节拍不会消费帧。连续消费 120 次更新后，160 × 90 的同一个目标仍是蓝色。恢复绘制的第一帧及之后三帧均为绿色。

两组暂停测试故意让绘制处理停顿约 600 ms。旧库 `76b717a4` 的隐藏恢复三项通过，暂停跳转后两组都没有触发交换，分别尝试读回 142、143 次仍没有结果。本包两组均确认交接过期，随后只收到要求重绘的通知，正常交换一次，首次读回即为目标帧。更早的 `318200bb` 缺少扩展，五个专项检查均明确返回失败。旧库的真实兼容回退另测。

记录在 `.build/polish/checks/new-hidden-app/`，用 `comparison.json` 匹配三个库的哈希和读回次数。没有把这项离屏测试当作 AppKit 上屏或物理显示延迟。

### 新包跳转后的截图

用同一份 Release 测试入口比较[换源重绘版](#2026-12-27-暂停截图和换源重绘)与本包。每行 16 次，都在可见窗口播放 24 fps 测试片段。色块每帧轮换，核对目标帧、最终播放位置、即时截图和稍后单独取得的参考帧。连跳之间相隔约 24 ms。计时从最后一次跳转后发起截图，到取得内存图像为止。保存文件和显示器上屏不在计时内。

| 操作 | 旧版正确 | 本包正确 | 旧版中位数 | 本包中位数 | 本包 P95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 普通单跳 | 16 / 16 | 16 / 16 | 178.385 ms | 51.966 ms | 101.491 ms |
| 平滑单跳 | 16 / 16 | 16 / 16 | 177.353 ms | 57.939 ms | 107.579 ms |
| 普通连跳 | 15 / 16 | 16 / 16 | 1 次错帧 | 55.675 ms | 94.551 ms |
| 平滑连跳 | 11 / 16 | 16 / 16 | 5 次错帧 | 46.351 ms | 67.191 ms |

加入 60 fps 和整窗被遮挡的组合后，单跳和连跳各 128 次，全部符合目标颜色、位置和窗口状态。两组中位耗时分别为 53.712 和 55.289 ms，P95 为 152.040 和 152.092 ms。P95 按第 ⌈0.95 × 样本数⌉ 项计算，每行仅 16 次，表内 P95 等于该行最大值。

在带计时的副本中，普通和平滑各测 32 次。目标帧进入视频输出队列到开始绘制的等待中位数分别为 0.110 和 0.226 ms，P95 为 0.419 和 0.648 ms。此处只计算渲染调度的一个环节。另有 32 次带计时的连跳均对色。原始记录在 `seek-basic15/`、`seek-full15/`、`cancellations-jump15/`、`seek-extra15/` 和 `checks/seeking-15.json`。

专门延后处理更新，检查 32 次停顿与恢复。8 次无额外停顿，16 次延后 590、740 或 950 ms。均读到目标画面。延后 2,460 ms 的 8 次请求在 2,000 至 2,024 ms 返回无图，恢复后参考帧正确。故意制造的停顿只用于检查超时和旧帧保护。见 `seek-fault15/verification.json`。

### 拖动、暂停和逐帧取图

用快速连续调用验证拖动时对旧请求的处置。每轮提交 6 个位置，前 5 个分别触发一次取图，最后一个位置同时请求 4 张。精确和关键帧跳转各 40 轮，400 个未完成的旧请求全部撤销，最慢 4.02 ms。最终 320 张都与播放器实际到达的画面和延后取得的参考图一致。精确模式落在对齐的目标帧，最后一组图齐备的中位耗时 76.48 ms、P95 为 198.75 ms。关键帧模式对应耗时为 40.42 和 48.42 ms，落点与请求相差 0.73 至 0.78 秒。没有更改跳转偏好。

20 段静置累计 73.41 秒。稳定暂停、跳转、逐帧、隐藏或恢复后，没有额外视频通知、绘制或交换。记录见 `seek-calm15/` 和 `checks/quick-drag15.json`。

| 逐帧轮换色块 | 正确 | 中位耗时 | P95 | 最长 |
| --- | ---: | ---: | ---: | ---: |
| 播放后暂停取图 | 128 / 128 | 29.669 ms | 36.505 ms | 39.214 ms |
| 暂停后前进一步取图 | 128 / 128 | 6.046 ms | 9.512 ms | 156.593 ms |

最长的一次发生在 24 fps 平滑播放、窗口完全被覆盖时，位置和色块正确。对主动取消、步进、跳转、继续播放、隐藏、纯音频和换源又进行了 56 次检查。其中 31 次与执行中的截图请求重叠，全部撤销，最慢 4.278 ms。另外 25 次不计作撤销。随后 56 组各 4 张并发截图与独立参考图相符。

连续逐帧试验 6 组共 216 次，画面均可读取，每次媒体时间前进 1/60 秒。将同一探针依次配上三版旧库，每次核对主程序 28 个 `__TEXT` 区段。各有 64 次基本暂停和逐帧检查通过。这 192 次使用正常时序，不能推及旧版本在长停顿或连续跳转时的行为。见 `checks/marker-verification15.json`、`cancellations-settled15/report.json` 和 `checks/step-comparison15.json`。

### 片尾与短时丢帧

第一组 18 秒 HEVC 4K60 播放共 9 次，均抵达真实片尾。结束时刻与按媒体时钟预计的偏差在 0.15 秒以内，解码丢帧均为 0。两次全程可见的平滑播放中，间歇弹幕的一次丢了 2 帧，显示丢帧率 0.258168%，未通过 `<0.1%` 门槛。空弹幕的一次通过。另 7 次主动遮挡或隐藏，均保留连续可见性检查的原始失败，分别丢了 14、4、0、1、5、0、0 帧。

为判断这个现象是否只发生在本包或开启弹幕时，用[后台优化前的普通播放版](#2026-12-27-普通播放与后台恢复)与本包另做 24 次可见窗口对照。两版使用相同的 Swift 测试入口、18 秒片段、VideoToolbox 和高质量配置，弹幕层开启，输入为 19 条间歇弹幕或空轨。每组 4 对，交替改变版本和条件的先后次序。下表逐次列出 5 秒预热后的显示丢帧。每轮只剩约 777 帧可统计，丢 1 帧就已超过门槛。

| 场景 | 旧版每次丢帧 | 本包每次丢帧 |
| --- | --- | --- |
| 平滑，间歇弹幕 | 5、0、0、0 | 0、0、0、0 |
| 平滑，空弹幕 | 3、0、0、0 | 0、0、0、1 |
| 普通，间歇弹幕 | 0、0、0、0 | 0、0、3、0 |

24 次均为持续可见，全部抵达片尾，解码丢帧为 0。两版各通过 10/12 次。新样本不能消除最初的失败，也不足以认定弹幕或某个构建是唯一原因。时间位置来自定期更新的统计，不能定位某一条弹幕。证据见 `presentation-run15/tail-verified-9.json`、`ends-9.json` 和 `visible-hevc15/verified.json`。

### 恢复窗口和换源的首次绘制

在绘制后、交换前读取测试进程自己的像素，核对第一次绘制的编号。另取窗口图检查稍后的显示结果。蓝、绿、红三个阶段分别对应隐藏前、恢复后和继续播放后的不同时间点。首张的编号及颜色和随后窗口图均匹配。下列时间从请求恢复到首次绘制后取样，不含显示器扫描。

| 组合 | 匹配 | 中位数 | 最长 |
| --- | ---: | ---: | ---: |
| 160 × 90 同一尺寸 | 16 / 16 | 4.74 ms | 19.75 ms |
| 常规尺寸 | 8 / 8 | 17.33 ms | 42.68 ms |
| 暂停保持或逐帧 | 8 / 8 | 17.21 ms | 28.30 ms |
| 换源及平滑模式切换 | 16 / 16 | 3.97 ms | 58.89 ms |
| 加载状态一到就安排恢复 | 8 / 8 | 1.08 ms | 68.55 ms |

最后 8 次在观察到加载状态后约 22 至 23 ms 请求恢复，其中两次早于读取重启事件。都没有显示上一文件的蓝色。3 次平滑启动从首次观察到同步帧标志到收到重启事件分别为 4.56、25.13、73.14 ms。换成没有后台消费扩展的 `318200bb` 旧库后，另 8 次同尺寸检查通过。见 `visual-meter15/`、`visual-swap15/`、`visual-swapExtra15/`、`checks/startup-swapExtra-15.json` 和 `visual-compat15/`。

还有 16 次在测试窗口被另一测试窗口完全盖住时取图。播放中 20 张正确，中位数 15.51 ms，最长 38.02 ms。暂停中 12 张正确，中位数 4.28 ms，最长 46.54 ms。遮挡期间仍可截图，与用户明确隐藏或卸载视频表面的处理不同。见 `presentation-shieldC15/covered-captures-16.json`。

### 不同帧率、倍速和窗口状态的片尾

在最初的 9 次之外又测了 37 次，含不同帧率、音视频时长不等、静音、遮挡、反复切换和 0.5 至 2 倍速。原始 46 次的媒体截止位置与素材时长相差均不到 0.25 秒，结束时刻相对预计值提前最多 0.234 秒、推迟最多 0.184 秒。解码丢帧、离屏处理失败、未配对的交换均为 0。44 次由 200 ms 采样明确记录到 EOF。另 2 次采到了 18 秒片尾位置，但缺少 EOF 事件，单独按原条件复跑均记录到 EOF。普通播放的 20 次中后台定时器启动为 0。平滑模式的 26 次中定时器启动和停止各 39 次。

这不是 46 次画质通过。原记录中 44 次刻意隐藏或遮挡，不能通过持续可见性检查。另外两次全程可见的成绩见上表之前的说明。普通模式 4K60 HEVC 2 倍速有一次 VO 丢帧 391，其中 390 帧计数增量集中在隐藏后的观测段。该段的音画偏差读数峰值约 315 ms。其它 45 次全程计数增量都不超过 14 帧。见 `presentation-run15/combined-tails-46.json`、`confirm-tail15/combined-tails-2.json`。

### 遮挡动画中的短暂可见

最初的 46 次中，按秒检查连续后台区间是否没有视频显示绘制和弹幕提交，有 45 次满足条件。一次用另一个窗口盖住平滑播放的测试中，前两个采样点都不可见，两点之间却有 9 次视频显示绘制、14 次弹幕提交，同期后台时钟关停又启动了 5 次。随后 7 秒计数没有再增加。用同一测试程序另跑一次未复现，原失败保留。

另在隔离的测试程序中逐次记录 AppKit 的窗口可见性通知。三次使用默认遮挡窗动画，切换中分别短暂报告可见 3、7、5 次。只关闭测试遮挡窗的动画后，三次都只报告一次不可见。另两次让测试窗各主动移开 5 次，观察到了所有切换。8 次稳定遮挡最后约 8 秒内均无新增窗口绘制和弹幕提交。这能解释按秒抽样的盲区。原始失败没有逐通知记录，不能逐帧还原当时的窗口状态。没有为此延迟应用的重显或改变其动画。证据见 `presentation-run15/offscreen-raw-46.json`、`single-cover15/` 和 `cover-events15/trace.json`。

### 自动连播与后台开销

在相同的 18 秒输入中验证下一集和取消倒计时。正常窗口与显式隐藏时有 3 次确实开始了下一段视频，另 1 次取消后仍在当前视频。将窗口移出屏幕显示顺序后再测两次取消，都没有误播。另以窗口替身模拟最小化，普通、平滑模式分别验证了推进和取消。10 组都读到 EOF，未操作真实 Dock。

两种播放模式各完成 21 个连续检查点。包括暂停中跳转、纯音频、20 次平滑开关、变更视频和音频源、12 次隐藏恢复、取得 3,840 × 2,160 原图和停止。正常停止后，普通模式离屏绘制和跳过各 71、224 次，平滑模式各 73、544 次。两组都已回报对应的交换，没有剩余后台时钟。记录在 `presentation-next15b/`、`presentation-window15/`、`presentation-miniModel15/` 和 `presentation-transition15/`。

按完全相同的 Swift 测试入口，对比后台优化前的普通播放版与本包。16 对均满足遮挡前可见、后台状态、媒体时钟、样本间距与实际 EOF 的要求。下表以遮挡或隐藏后第 1 至 8 秒为采样段，分别列出各配置的中位数。CPU 为测试进程，单核满载按 100% 计，按机器时基换算。GPU 忙时包含整机其它进程，不能用此估算整机瓦数。

| 4K60 HEVC | 对数 | CPU 占用 | 整机 GPU 忙时 | 预热后 VO 丢帧 |
| --- | ---: | ---: | ---: | ---: |
| 普通隐藏 | 3 | 39.91% → 18.54% | 47.07% → 3.79% | 0 → 1 |
| 普通遮挡 | 3 | 39.03% → 17.42% | 45.86% → 0.21% | 0 → 0 |
| 平滑隐藏 | 3 | 41.16% → 18.35% | 46.38% → 4.00% | 9 → 14 |
| 平滑遮挡 | 3 | 39.01% → 18.37% | 45.00% → 0.21% | 14 → 13 |

采样段两版都没有窗口视频绘制或弹幕提交。本包不再反复画小目标，按普通节拍每秒消费约 60 次，平滑模式约 116 至 117 次。其它两组分别为 720p24 和 720p120 隐藏，各 2 对，CPU 中位数从 18.14% 和 48.16% 降至 10.16% 和 21.42%。720p120 的 VO 丢帧中位数从 4 增至 9.5。所有后台操作都破坏了全程可见条件，因此原始画质判定均为失败。见 `presentation-run15/fair-calibrated-32.json`。

### 两倍速失速和计数滞后

对上面的 4K60 HEVC 使用独立的临时 libmpv 副本，每个线程只往定长缓冲记录时间。停止后按帧编号与 PTS 对齐了 1,080 帧。一次 18 秒合成视频同时出现正常和持续迟到区间，实验按预定条件在这一轮停止。副本没有进入交付包。

- 正常段的 120 帧可用约 1,000 ms，同步提交数据包与接收帧共耗 850.04 ms。持续失速开始时，提交一包用时 21.18 ms，当帧进入输出队列时已经超过期限 9.97 ms。入队到判定丢帧只用了 0.035 ms。
- 在连续迟到的 431 帧中，目标时间推进 3,591.68 ms，相邻入队间隔合计 3,805.82 ms。`avcodec_send_packet` 累计 3,609.00 ms。所有 431 帧入队前已经过期，其中 395 帧被舍弃，36 帧被约 100 ms 的保护机制放行。两种宿主交接均未超时。从前一帧入队到下一次请求图像累计只有 21.41 ms。即使全部省掉，也无法填平这一段的 214.14 ms 差额。
- 以上是函数调用的墙钟时间，包含同步等待和调度，不能确定硬件的实际解码耗时。健康与失速区间对应不同画面和时刻。没有据此调整 Swift 的刷新节拍、丢帧策略或音画同步。

此次逐帧记录还暴露了旧测量方法的误差。整段有 410 次 VO 判丢，其中 409 帧在入队时已过期。性能入口取的是约每秒更新一次的统计，预热起点读到 1，结束时读到 364，报告增量 363，结束累计值少了 46。**本节及之前各节的旧包 VO 数字均为当时检查程序的采样值**，不能理解为逐帧精确计数。单独记录的首帧、截图、曝光、内存、连续性及后台交换各有自己的采样来源。原始证据在 `.build/polish/checks/pacing-lab15/` 的 `REPORT.md`、`run1/frames.csv` 及 `run1/trace.csv`。

### 遮挡操作与正常速度的调度

在 11 段独立的 HEVC 4K60 实播中，逐个测试完全遮挡时的取图、暂停后跳转、弹幕、继续、音频和显示模式切换。13.5 至 30.8 秒的采样点都确认窗口不可见，恢复后视频和音频继续推进。四次 3,840 × 2,160 取图非空，普通、普通暂停、平滑及平滑暂停时分别为 65.80、16.35、94.38、14.65 ms。另与时间轴修复版对照，同样约 19 秒的完全遮挡区间，带弹幕时原有的 1,140 次窗口视频绘制、1,979 次弹幕提交均降至 0，媒体时间继续推进约 19 秒。

用四个普通播放进程交替开关普通帧更新通知。16 对有效时间区间，两侧各 4,605 帧。从待绘制通知到进入渲染，先在进程内统计，再取四个进程的中位数，P50 从 6.037 降至 0.085 ms，P95 从 8.291 降至 0.164 ms。这里不含播放器拿到帧前的等待、GPU、合成和显示。证据在 `presentation-run15/` 的 `actions-confirmed.json`、`comparisons-8.json` 和 `epoch-verified-4.json`。

随后新旧版交替运行了 36 次可见窗口速率对照。各 18 次均采到了 EOF，旧版 5 次、本包 6 次通过原先采样口径下的画质要求。以中段实际绘制调用计，1080p30 两倍和 4K60 HEVC 一倍均约每秒 60 次。4K60 两倍的 HEVC 两次仅为每秒 9.08、9.26 次，H.264 为 12.34、13.17 次。4K120 的 H.264 为 10.17、9.21 次，HEVC 为 87.08、118.98 次。见 `presentation-run15/speeds-36-confirmed.json`。

## 2026-12-28 计数修复版性能复测

### 版本与检查范围

Apple M1 Max，macOS 27.2.1。此包要求 macOS 27.0 及以上、Apple Silicon。采用本地临时签名，未公证。离线诊断的计数方式有变化，应用日常播放设置与上一包相同。全量测试、实际窗口与未覆盖项目见[功能对照](Parity.md)。

| 产物 | SHA-256 |
| --- | --- |
| 满屏-arm64-本地测试.zip | `daf44d3d86fa5da45189fa623e6615e34208e27bb9a94df3b5df88eb0dde1e7d` |
| 主程序 | `3759204c573d95108494cb1211297225b0894d8ee3499ec4570f2c2cde4d32c1` |
| 性能副本主程序 | `666c8d06a93d343c8729b58161222947c58f13f46e849e0ccea8249fc0a002d5` |
| 包内 libmpv.2.dylib | `73523ff87230dfebaa3b7599f4884d8ee08feda8ff1f06544750a31296e04ed3` |

ZIP 共 51,897,155 字节。复查条目名编码与 CRC，将解压后的 281 个文件逐一核对内容和可执行权限。46 个 Mach-O 均检查了签名、架构、最低系统和依赖。隔离性能副本和交付包主程序的 UUID 同为 585B3B95-9364-3157-B7C9-78A2AFD1436D，28 个 `__TEXT` 区段相同。用于观察帧号、队列事件、代码覆盖的单独探针没有加入交付包。资源目录编译时生成的图标条目名和摘要随构建变化。在两个独立进程分别从两版包读取 `AppIcon`，用 AppKit 渲染浅、深主题下 16 至 1,024 像素的 7 种尺寸。14 组 RGBA 摘要完全一致。见 `checks/icon-pixels16/results.json`。

### 起止计数与逐帧核对

在本机隔离播放中，预热结束和播放结束时都通过播放器命令队列即时读取丢帧计数。两次必须属于同一个媒体世代。计数不合法、倒退或引擎发生变化时，不把结果当作零丢帧。正常播放不新增轮询。各秒样本仅供定位时段，仍可能滞后。

把测试用应用配上同一份逐帧计时库。下表以逐帧 VO 判丢数核对诊断的结束累计值。每次计时缓冲未溢出。预热后增量是结束累计值减去预热时的读数。最后一个周期读数只做对照。

| 窗口与倍速 | VO 判定数 | 库内判丢与诊断结束累计 | 末次周期读数 | 预热累计 | 增量 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 可见 1.0 倍 | 1080 | 2 | 2 | 2 | 0 |
| 隐藏 2.0 倍 | 1080 | 397 | 382 | 7 | 390 |
| 可见 2.0 倍 | 1080 | 2 | 2 | 1 | 1 |

两倍速隐藏时，周期样本比实际计数少 15 帧。新的结束累计值补齐了这部分。检查记录在 `.build/polish/checks/perf-endpoints16/`，库内逐帧数据在 `checks/pacing-lab15/run-boundary16-*/trace.csv`。临时计时版本用于交叉核对计数，不作为常规播放的性能成绩。

### 下载恢复和未完成文件

复用同一份回环媒体、包内 FFmpeg、临时数据库和下载队列。两个附加弹幕失败场景，主文件发布后遗留的分轨和元数据合计从修复前 3,996,144 字节降到 0。主文件发布冲突时仍保留重试材料，移开冲突项后无需重下。原有 XML 和额外添加的说明文本保持不变。

| 配置 | 续传视频起点，字节 | 续传音频起点，字节 | 校验成品 | 完成后分轨残留，字节 |
| --- | ---: | ---: | ---: | ---: |
| Debug | 294,912 | 7,168 | 10 | 0 |
| Release | 262,144 | 7,168 | 10 | 0 |
| 覆盖率构建 | 262,144 | 7,168 | 10 | 0 |

检查每份完成记录与文件哈希、合并后的独立音视频有效载荷，以及取消后请求的实际范围。三组配置使用相同的测试输入，成品数量不相加。见 `.build/polish/checks/download-roundtrip16.json`。

### 同时段交替测量跳转截图

在同一台 Mac 上对比[换源重绘版](#2026-12-27-暂停截图和换源重绘)和这次交付版。两个可测试 Release 版本使用逐字节相同的 Swift 测试入口，分别装入与各自应用一致的签名媒体库。计时从最后一次提交跳转后发起截图，到读回内存图像为止。每次检查源标记、播放器最终位置和约 440 ms 后再次取得的参考图。连跳的两条指令间隔约 24 ms。

每个场景测两对，各自交换先后顺序。共 16 个进程，全部满足可见性和显示器状态要求。每种模式、每个版本各 32 次。表中单跳两侧全部正确。旧版连跳有错图，因此不把其返回耗时当作成功取得目标帧的时间。

| 可见窗口，24 fps | 旧版正确 | 新版正确 | 旧版中位数 | 新版中位数 | 新版 P95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 普通单跳 | 32 / 32 | 32 / 32 | 183.026 ms | 64.983 ms | 117.394 ms |
| 平滑单跳 | 32 / 32 | 32 / 32 | 183.617 ms | 63.759 ms | 118.053 ms |
| 普通连跳 | 28 / 32 | 32 / 32 | 4 次中间帧 | 67.764 ms | 126.527 ms |
| 平滑连跳 | 27 / 32 | 32 / 32 | 5 次中间帧 | 66.579 ms | 115.609 ms |

此前未交替的 24 fps 单跳抽测，上一包的普通和平滑中位数为 51.97、57.94 ms，这次为 60.18、65.13 ms。程序启动顺序、当时系统状态与不同轮次的波动均会影响结果。上表以同一时段交替运行的全部样本为准。记录见 `seek-counterbalanced16/verified.json`、`report.json` 和各自的主机采样。

单独的完整组合含 24、60 fps，普通和平滑模式，窗口可见或完全被覆盖。每种组合 16 次。下表两个跳转项目包含上文未交替的抽测，不包含交替复测。暂停和逐帧另用同一批逐帧换色的片段检查。P95 取按耗时排序的第 ⌈0.95 × 样本数⌉ 项。

| 取图前的操作 | 正确 | 中位数 | P95 | 最长 |
| --- | ---: | ---: | ---: | ---: |
| 单次跳转 | 128 / 128 | 66.831 ms | 195.917 ms | 214.573 ms |
| 连续两次跳转 | 128 / 128 | 72.474 ms | 195.100 ms | 213.981 ms |
| 正在播放时暂停 | 128 / 128 | 32.122 ms | 38.853 ms | 42.012 ms |
| 暂停后前进一步 | 128 / 128 | 8.091 ms | 10.830 ms | 30.505 ms |

另做 80 轮快速变更目标，精确与关键帧各 40 轮，400 次被取代的请求都及时撤销，最长用时 4.19 ms。最后位置的 320 张图都与实际落点和参考图一致。关键帧模式的落点与指令值相差 0.730 至 0.855 秒，精确模式无可见偏差。20 段暂停静置累计 73.66 秒，没有新增通知、视频绘制或交换。

故意延后处理更新的 32 次检查通过。停顿 590 至 950 ms 后仍可读回目标图。8 次延后 2,460 ms 时均在 2,003 至 2,027 ms 超时且不交付旧图，恢复后独立读图正确。另 56 次中断操作有 54 次与在处理的截图重合，均已撤销。三版旧库正常时序下的 192 次基础核对通过。6 组保持绿色的逐帧试验共 216 次均成功，最慢 184.37 ms。这一组用于验证能否取图，区分相邻帧以上表的变色素材为准。

记录见 `checks/seeking-16.json`、`checks/quick-drag16.json`、`checks/marker-verification16.json`、`seek-fault16/verification.json`、`cancellations-settled16/report.json` 和 `checks/step-comparison16.json`。

### 重显与换源首帧

在同一组色块素材中，分别读回首次绘制的像素和后续窗口画面。逐次核对绘制编号，确保第一张就对应目标时间。耗时从请求恢复到首次绘制后的取样，不含操作系统合成和物理显示。每行均为独立进程的样本。

| 操作 | 正确 | 中位数 | 最长 |
| --- | ---: | ---: | ---: |
| 同为 160 × 90 像素的目标 | 16 / 16 | 7.87 ms | 15.09 ms |
| 常规尺寸恢复 | 8 / 8 | 30.70 ms | 51.22 ms |
| 保持暂停或逐帧 | 8 / 8 | 22.66 ms | 44.43 ms |
| 换源与切换平滑模式 | 16 / 16 | 8.70 ms | 73.04 ms |
| 载入后立即安排恢复 | 8 / 8 | 5.45 ms | 68.22 ms |

最后 8 次在观察到载入状态后 21.83 至 25.64 ms 就请求重显。3 次请求早于客户端读取播放重启事件，首帧仍来自新视频。换到缺少后台消费扩展的旧媒体库后另外 8 次也匹配。完全遮挡时，20 次播放中截图的中位耗时为 24.14 ms，12 次暂停截图为 13.75 ms，各次取图正确。

记录在 `visual-meter16/`、`visual-swap16/`、`visual-swapExtra16/`、`visual-compat16/`、`checks/startup-swapExtra-16.json` 和 `presentation-shieldC16/covered-captures-16.json`。目录中的 16 代表本地构建批次。

### 短片的画质和片尾

在 120 Hz 显示器上播放约 18 秒的本地视频，预热约 5 秒后开始计数。要求连续可见、实际输出视频，并且视频输出（VO）和解码合计丢帧率小于 0.1%。一段 4K60 短片参与计算的约有 776 帧，丢一帧就已超限。以下均为本版的独立运行。

| 视频及窗口条件 | 模式 | 通过次数 | VO 丢帧 | 解码丢帧 |
| --- | --- | ---: | --- | ---: |
| 720p H.264，间歇弹幕 | 普通 | 5 / 5 | 均为 0 | 0 |
| 同上 | 平滑 | 5 / 5 | 均为 0 | 0 |
| 4K60 HEVC，间歇弹幕 | 普通 | 4 / 4 | 均为 0 | 0 |
| 同上 | 平滑 | 0 / 4 | 2、2、2、3 | 0 |
| 4K60 HEVC，空弹幕 | 平滑 | 0 / 4 | 7、3、1、4 | 0 |

720p 各测 23.976、24、25、30 和 59.94 fps。平滑模式每秒绘制 119.98 至 120.01 次，普通模式约按片源帧率绘制。两组实测媒体时间与经过时间之比均在 0.997 至 1.002 之间。绘制次数不能证明面板实际显示的帧数。另有旧版 12 次 4K60 对照使用周期缓存读数，不能直接比较新旧丢帧差。记录见 `check-cadence16/checked.json` 和 `visible-hevc16/verified.json`。

另取 4 次 4K60 平滑播放，换用带计时的本地媒体库检查引擎决定。每次入队和出队的 1,080 帧逐一匹配。预热后，两次全程可见各丢 1 帧，两次隐藏各丢 10、9 帧，均处在显示同步路径。4 次都还出现了一次约 210 ms 的渲染等待超时，发生在最后一帧已被取走两次之后。它与前面的丢帧决定时间不同。首次检查要求完全没有超时，因而失败。随后保留原始逐帧记录，另列发生时间和帧号，四次均未列为画质通过。见 `checks/perf-endpoints16/smooth-timing.json`。

单独测 46 组片尾，包括按不同帧率和 0.5 至 2 倍速播放、遮挡和恢复。末次取样相对预估结束时刻的误差为 −0.234 至 +0.476 秒，全部播放到距标称片尾 0.061 秒以内。46 组后台绘制与交换计数均已配平，定时器停止。约每 200 ms 取样时，45 组直接读到 EOF，余下的 60 fps 平滑隐藏组在独立复测时读到 EOF。原始画质判定为 46 次失败，其中 44 次不满足全程可见，另两次可见平滑播放分别丢 5 和 6 帧。

在这 46 组中，隐藏播放 4K60 两倍速时，普通和平滑模式分别丢了 641 和 315 帧，音画时差的绝对值峰值分别约为 1.18 秒和 0.61 秒。到达片尾不代表中途播放流畅。详见 `presentation-run16/combined-tails-46.json`、`presentation-run16/offscreen-audit-46.json` 及 `confirm-tail16/combined-tails-1.json`。

### 自动连播与播放状态切换

播放 18 秒的本地分段。可见、隐藏画面或移出整扇窗口共 6 次，另 4 次使用测试窗口模拟最小化状态和通知，未操作 Dock。每次都观察到倒计时和片尾。5 次自动切到下段，5 次取消后停留在原分段。下一段由测试驱动在应用收到新清单时装入本地媒体，实测均恢复硬解，前一秒多各绘制 68 至 140 次。这些结果只覆盖本地状态切换。

普通和平滑各走 21 个检查点，包括暂停跳转、纯音频、切换平滑模式 20 次、切换视频和独立音轨、连续隐藏恢复 12 次、截图及停止。停止时后台绘制累计 71、82 次，跳过绘制累计 217、521 次，分别与交换数匹配。见 `presentation-next16b/summary.json`、`presentation-window16/summary.json`、`presentation-miniModel16/summary.json` 和 `presentation-transition16/summary.json`。

### 后台播放的开销

用相同的测试程序分别链接[普通后台恢复版](#2026-12-27-普通播放与后台恢复)与本版，按轮次交换先后顺序。16 对记录均满足状态、时钟、采样间距和实际 EOF 要求，无剔除。隐藏或完全遮挡后，取第 1 至 8 秒统计。进程 CPU 按系统时基计算，100% 等于一个核心满载。GPU 忙时为整机数据，包含其它应用。下表为中位数，末列为新版后台每秒处理视频帧的次数，包含平滑模式对同一源帧的重复处理。

| 4K60 HEVC | 对数 | 进程 CPU | 整机 GPU 忙时 | 新版每秒处理次数 |
| --- | ---: | ---: | ---: | ---: |
| 普通隐藏 | 3 | 39.56% → 17.48% | 46.79% → 3.36% | 59.98 |
| 普通遮挡 | 3 | 37.71% → 16.78% | 45.23% → 0.14% | 60.00 |
| 平滑隐藏 | 3 | 37.96% → 17.78% | 46.50% → 2.92% | 117.34 |
| 平滑遮挡 | 3 | 41.80% → 18.33% | 44.93% → 0.08% | 117.28 |

这段时间两版都没有新增窗口视频绘制或弹幕提交。旧版持续向较小的离屏缓冲区绘制，新版在不需要截图或恢复画面时跳过该步骤，同时继续消费帧并通知引擎。本版平滑隐藏和完全遮挡时预热后 VO 丢帧中位数仍为 12 和 15。旧版计数可能滞后，不能据此推算相差的帧数。

另外 4 对是 720p24、720p120 各 2 对。隐藏时进程 CPU 中位数分别为 19.00% → 11.17%、46.14% → 21.76%。本组所有试验均主动中断连续可见，原始画质判定全部为失败。见 `presentation-run16/fair-calibrated-32.json`。

### 关闭播放器的主线程等待

平滑短片的最后一帧在退出过程再次进入交接，促使我们另测播放页的关闭操作。第一次测试把已暂停时的“无需持续呈现”误判为不可见，第五项中止。修正测试条件后，以窗口、遮挡、视图归属和隐藏状态确认可见，活动播放仍要求播放器持续呈现。采用同一份约 18 秒的 4K60 HEVC 输入，在播放、暂停和自然片尾分别测关闭播放器及退出应用。前后两个相反的顺序共 24 次，以下列出两次原始读数。

| 平滑模式 | 关闭播放器，ms | 退出应用，ms |
| --- | ---: | ---: |
| 播放中 | 203.32、209.41 | 469.58、470.41 |
| 暂停 | 211.77、3.59 | 281.58、286.88 |
| 到达片尾 | 211.89、211.68 | 288.01、287.85 |

计时覆盖主线程上的 `AppModel.closePlayer()` 或 `AppModel.shutdown()` 同步调用。返回列表后系统完成绘制、整个进程关闭以及 Dock 动画都不在此区间。关闭后另等 260 ms 再释放闲置引擎，测得耗时约 4 至 5 ms，不能据此断言立即复用也没有等待。

另外用两个计时副本收集了 10 次帧交接和 8 次分段计时。一次平滑关闭的 `stop` 在约 0.04 ms 内返回，复位着色器时等待约 205 ms。一次平滑退出在复位倍速时等待约 196 ms。两段等待分别与底层 VO 等待帧被取走的超时重合。关闭时消费者已停止，旧视频输出仍可交帧，调用者随后同步等待复位或释放资源。等待发生在哪次调用上受调度影响。

详见 `presentation-close16d/summary.json`、`checks/close-endpoints16/measurements/` 及 `presentation-close-phases16/measurements/`。

## 2026-12-28 关闭等待修复版

关闭播放器时，应用先通知随包媒体库取消旧视频的帧交接，再同步清理播放器。等待消费和等待交换这两个阶段都能退出。取消未交付的帧时不额外回报交换，不计作超时丢帧。已经取走的帧仍按原有路径回报交换。平时显示、自然片尾、暂停和截图保留原有逻辑和 200 ms 的交接期限。

再次使用同一个引擎时，需要新使用者的代次、载入的播放列表条目和新帧的编号都符合条件，旧通知无法恢复交接。缺少扩展的旧版媒体库继续使用原有流程，仍可能需要等待超时。可复现实验见[开发说明](Development.md#隐藏恢复第一帧和暂停跳转)。

### 本地交付包和离线测试

Apple M1 Max，macOS 27.2.1。本版要求 Apple Silicon 和 macOS 27.0 或更新的系统，使用本地临时签名，未公证。下面的验证使用同一组正式构建输入。自动化窗口与媒体命令通过不同的测试入口运行，在相应小节注明。

| 产物 | SHA-256 |
| --- | --- |
| 满屏-arm64-本地测试.zip | `2660758a5117e25be538a57159f5b199ecfe4bdf0997d3c34e9b71b8ee810b5a` |
| 主程序 | `7144b8223060e0088d54d3606ac903221416d50981338928b990c5066d1bff66` |
| 隔离性能副本主程序 | `3fbbfdcb9612e5e9f6759d3d2568ddbf99a1cf9f42307c41e107196209df208e` |
| 包内 libmpv.2.dylib | `9cfaa86ba02f7bbae70b5bcfd13f06bbf971e4ddf4df0e400ed99ed6a6765b83` |

ZIP 共 51,896,806 字节，344 个条目均有 UTF-8 标记。解压后将 281 个文件与应用逐一核对，文件内容、可执行权限和签名一致。检查了 46 个 Mach-O 的 arm64 架构、系统版本、签名、RPATH 和依赖。相对于计数修复版，二进制文件仅主程序和 libmpv 变化。隔离性能副本主程序与包内主程序的 UUID 同为 `272290B6-DD02-3324-9D95-CF13867F9547`，`__TEXT` 的 28 个区段内容一致。FFmpeg 和应用均未加载包外的 Homebrew 库。独立的覆盖率、窗口和计时程序未放入 ZIP。

应用图标在两种外观、7 种尺寸下分别读回 RGBA，14 份结果都与上一版相同。Debug 通过 1,022 项，Release 通过 927 项，均无失败、各按条件跳过 4 项。编译警告按类别和内容去重后，与计数修复版一致。分组及跳过范围见[功能对照](Parity.md)。

使用包内媒体库与当前 C 桥独立执行 8 个 CGL 检查，含隐藏恢复 3 个、暂停跳转 2 个、关闭后复用 3 个，全部通过。使用相同的检查入口，计数修复版通过前 5 个，缺少新接口的 3 个按预期失败。在本版的关闭用例中，保留待消费帧或待交换帧直接停止，耗时 0.051 至 0.145 ms。另加等待实际 VO 清理的条件时，待消费帧一组包含故意加入的 40 ms 延迟，耗时 42.008 至 51.373 ms。3 个用例共复用 12 次，重新取得首帧耗时 1.864 至 2.508 ms，第一帧颜色和暂停起播条件均符合预期。这些是小尺寸纯色输入的底层耗时。

记录见本地 `.build/polish/checks/` 中的 `verified-flow17-zip.log`、`icon-pixels17/results.json`、`swift-test-groups17.json` 和 `new-hidden-app17/results.json`。

### 立即重开和连续复用

本测试核实关闭后的工作是否推迟到了下一次打开。使用同一份可测试 Release 主程序，分别配计数修复版和本版的媒体库。两个副本的 28 个代码及只读数据区段逐一相同。每版运行四组，交替调整先后顺序、普通与平滑模式、24 和 60 fps、起播位置。调用关闭后立即请求打开，不插入人为延迟。使用蓝、绿、红三段色块作为输入，核对时钟、首张请求取得的原尺寸截图以及之后的绘制进度。

两版各 56 次打开，实际复用引擎各 52 次，包含 10 次暂停起播和 10 次隐藏后关闭。每次读回的画面正确。按上个视频的模式分组，下表从上次关闭到取得新画面计算，包含新页面的初始化、媒体载入、轮询和取图。测量终点不是屏幕上出现第一帧的时刻。

| 上个视频 | 每版衔接次数 | 旧库中位数，ms | 新库中位数，ms | 旧库最长，ms | 新库最长，ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| 普通 | 26 | 357.81 | 340.61 | 547.68 | 548.48 |
| 平滑 | 26 | 483.20 | 344.34 | 713.19 | 468.19 |

这批短时循环中，平滑关闭同步耗时中位数为 1.44 → 4.51 ms，最长为 207.37 → 12.26 ms。旧库只有两次超过 150 ms。单次关闭中位数略增，较长的停顿减少了。四组结束时立即清理引擎池，耗时中位数为 163.98 → 58.47 ms。详见 `presentation-reopen17/verified.json` 和 `checks/reopen-legacy17/identity.json`。

### 关闭、退出和下一次主线程调度

对比计数修复版和关闭等待修复版。控制程序的 Swift 源码完全相同，两侧分别链接对应的可测试 Release 模块和随包 libmpv。每次运行都用新的进程，窗口可见，播放 4K60 HEVC 本地测试片。两个版本交替在前运行，每对都保留。下表计时从主线程进入关闭或退出流程开始，分别到同步调用返回、以及其后排入主线程的任务得到调度。二者都没有测到物理屏幕的显示时刻。

| 操作 | 对数 | 同步耗时中位数，ms | 下一次主线程调度中位数，ms |
| --- | ---: | ---: | ---: |
| 普通播放中关闭 | 4 | 2.43 → 11.53 | 73.31 → 86.66 |
| 平滑播放中关闭 | 4 | 207.13 → 5.21 | 285.02 → 79.44 |
| 普通播放中退出 | 4 | 71.06 → 75.07 | 88.62 → 90.48 |
| 平滑播放中退出 | 4 | 472.24 → 75.27 | 488.56 → 91.09 |
| 普通暂停后关闭 | 2 | 3.71 → 1.58 | 83.59 → 75.94 |
| 平滑暂停后关闭 | 2 | 109.04 → 4.15 | 176.36 → 81.59 |

第一轮普通播放关闭的四对结果均偏慢，另加入 16 对相同条件的独立复验，中位数为 5.03 → 3.54 ms。合计 20 对的同步中位数为 4.65 → 4.02 ms，最长为 213.45 → 20.73 ms。下一次主线程调度的中位数为 73.94 → 79.09 ms。这组样本未显示普通模式的主线程调度提速。

另将播放、暂停和自然片尾分别运行两次，普通与平滑的关闭、退出共 24 次。新版平滑模式关闭同步用时最长 8.05 ms，退出最长 81.06 ms。还用相同方法复验两个带内部计时的构建。8 次分段检查中，开始关闭后的 VO 等待超时从 4 次降到 0 次。另 10 次逐帧检查中，最后一次取走帧之后的超时从 8 次降到 0 次。部分播放仍有发生在开头的超时，需单独判断。

记录在 `presentation-close17d/paired/verified.json`、`presentation-close17d/ordinary-expanded/summary.json`、`checks/closing-flow17.json` 及 `checks/early-frame-times17.json`。

### 起播时的第二次交接

新建进程和可见窗口，读取本地 4K60 短片约前三秒的帧队列、渲染和应用读取播放重启事件的时间。9 次平滑起播中，4 次先取到第一个视频帧，随后同一帧的重绘在报告首帧交换前就已到达。归还原交换后，仍有约 210 ms 没有取走这个重绘，下一帧虽已排队，也需等到超时才能交付。3 次普通起播未见该现象。这里记录客户端取走事件的时间，无法直接确定引擎何时发出事件。

对独立测试副本加入一次唤醒，在原交换报告后检测到待重绘帧才触发。9 对控制中，原有处理的 9 次有 5 次在重绘上超时。附加唤醒的 9 次没有在这个重绘上超时，但有 1 次在下一个已开始显示的同步帧上等待重复呈现，仍超时。首帧被取走至客户端读到重启事件的中位时间为 206.01 → 27.87 ms。到媒体 0.5 秒帧被取走的中位时间为 766.02 → 582.88 ms。首次汇总误把属性记录先于载入时间标记视为错误，已按名称定位唯一标记并复用原有 4 份日志。所有 18 次对照均计入。

同步重复帧必须遵守显示时钟，不能像未使用的旧画面一样直接丢掉。上述临时副本只用于诊断。详见 `presentation-entry-phases17/measurements/observed.json` 和 `presentation-entry-replay17/paired-run/`。

## 2026-12-28 起播与关闭复验

### 本次测试包

在 Apple M1 Max、macOS 27.2.1 上本地构建。目标为 Apple Silicon、macOS 27.0 或更新版本。ZIP 内的应用采用临时签名，未公证。签名应用使用正式构建输入，未包含额外测量用的库或覆盖率程序。没有替换已安装的应用。

| 文件 | SHA-256 |
| --- | --- |
| 满屏-arm64-本地测试.zip | `61e04dccdf282c509181c860479ab02aec6cf2f618a451589c3a31dcd0ad1eaa` |
| 主程序 | `4e1fc86b11e13651d2f3b2c2e28323210aad00a920b44b27efdbcc04a28d01b7` |
| 性能副本主程序 | `231239ad917d0407de9c22a0bcbc6575e80819ed18aabc426511b9674eb9ddce` |
| 包内 libmpv.2.dylib | `9cfaa86ba02f7bbae70b5bcfd13f06bbf971e4ddf4df0e400ed99ed6a6765b83` |

ZIP 共 51,898,436 字节。还原 281 个文件，逐一核对内容和可执行权限。签名、46 个 Mach-O 的架构、系统版本、运行时搜索路径和依赖均通过。隔离性能副本与本地包主程序 UUID 同为 `F259C515-B31A-3AF3-B57A-C60346FFA0D3`，28 个 `__TEXT` 区段相同。两种外观下 7 种尺寸的应用图标均与上版一致。

Debug 通过 1,025 项，Release 通过 930 项，均无失败，各跳过 4 项。另用包内媒体库通过 8 项 CGL 检查。待消费或待交换时停止的同步耗时为 0.057 至 0.165 ms，12 次复用重开后取得首帧的耗时为 1.643 至 1.962 ms。这里测的是 160 × 90 色块的底层交接耗时。

### 平滑起播的重绘与重复帧

窗口起播时，首帧还没完成交换就可能收到同一帧的重绘。代码在实际归还这次交换后复查一次，只允许在小缓冲区消费仍待处理的重绘，成功后才归还另一次交换。同步重复帧沿正常显示路径绘制，要求本次起播已成功绘制新同步帧，且已进入同一窗口的后续显示刷新。暂停、遮挡、解绑和换源会使先前的条件失效。

使用相同的 Swift 测试入口和同一份带计时的媒体库，对比[关闭等待修复版](#2026-12-28-关闭等待修复版)和本版。两应用包实际捆绑的媒体库也逐字节相同。交替运行共 32 个独立进程，普通模式各 4 次，平滑模式各 12 次。每次在可见窗口播放同一段 4K60 HEVC。以下时间从首次取走源帧算起，取各轮的中位数。

| 平滑模式 | 旧版 → 本版 |
| --- | ---: |
| 出现视频输出等待超时的次数 | 7 / 12 → 0 / 12 |
| 应用读取播放重启事件，ms | 204.74 → 28.71 |
| 取到媒体 0.5 秒处或之后的首帧，ms | 770.18 → 590.74 |

读取重启事件的时间受应用取事件的时机影响。最后一项包含前半秒视频的实际播放时间。它们都不等同于显示器呈现延迟。普通模式超时次数为 0 / 4 → 0 / 4。记录在 `presentation-entry-phases18/paired/summary.json`。

本版 12 轮平滑起播都观察到了先后到达的首帧和重绘。11 轮在应用读到重启事件前已经取走了该重绘。4 轮共 8 次在这一期间继续取走同步重复帧，未见超时。重绘从取走到报告交换的中位时间为 13.16 ms，最长 60.57 ms，仍会随首次绘制负载波动。详见同目录 `before-event.json`。

### 关闭和立即重开

以[计数修复版](#2026-12-28-计数修复版性能复测)为对照，在同一台机器上交替运行实际关窗流程，记录主线程同步返回、下一次主线程任务执行的时刻。退出一栏计至应用清理函数返回，未计入系统退出动画。普通播放关闭包括 4 对基础测试和另 16 对扩展测试。表中普通播放的中位数没有明显改善，较长的停顿减少。

| 播放 4K60 时的操作 | 对数 | 同步中位数，ms | 下次主线程调度中位数，ms | 同步最长，ms |
| --- | ---: | ---: | ---: | ---: |
| 普通模式关闭 | 20 | 4.14 → 5.75 | 78.12 → 77.14 | 222.66 → 27.99 |
| 平滑模式关闭 | 4 | 205.65 → 5.42 | 277.67 → 80.97 | 208.12 → 23.36 |
| 普通模式退出 | 4 | 79.77 → 80.73 | 96.13 → 93.29 | 85.15 → 87.95 |
| 平滑模式退出 | 4 | 478.55 → 77.28 | 493.28 → 100.66 | 486.33 → 84.92 |

使用本版相同的应用代码，分别装入旧库和新库，交替改变视频帧率、颜色和播放模式。每版打开 56 次，其中 52 次复用现有引擎，含 10 次暂停起播和 10 次隐藏后关闭，全部核对目标色块。上段为平滑播放时，从关闭到新页面取回正确截图的中位耗时为 490.35 → 352.27 ms，最长为 759.94 → 733.27 ms。普通模式的中位耗时为 337.15 → 351.49 ms。该指标包括页面初始化、载入媒体和取图。

另用带计时的本地媒体库测 8 次关闭及退出。发起关闭后，渲染器等待超时次数为 4 → 0。见 `checks/closing-flow18.json`、`presentation-close18d/ordinary-expanded/summary.json` 和 `presentation-reopen18/verified.json`。

### 回环下载和覆盖率

Debug、Release 和带覆盖率记录的应用运行同一组本地任务。三组都在视频写入 262,144 字节、音频写入 7,168 字节后主动中断，重新请求的起始位置与实际保存长度相同。各自验证了 10 个完成记录、对应文件及合并后的独立音视频内容。两条附加导出失败的任务在主视频发布后没有残留分轨。目标文件名冲突的那次操作保留了 3,996,753 字节以供重试。取消和重试没有动到独立的说明文件。见 `checks/download-roundtrip18.json`。

[覆盖率报告](Parity.md#代码覆盖与界面补测)另行合入快速重开、暂停和退出的 6 次运行。此次补测命中了此前未执行的引擎复用、载入代次检查等 44 行改动。全部测试输入共覆盖应用三个目标的 58,092 / 79,502 行。libmpv 内部、外部服务和实际设备不在此统计范围内。

### 暂停、跳转和逐帧截图

对比[换源重绘版](#2026-12-27-暂停截图和换源重绘)与本版。用相同的可见窗口、24 fps 输入和测试入口，每个场景测两对，交换先后次序。16 个进程均符合可见条件，未剔除样本。从最后一次提交跳转后发起截图，到读回内存图像为止，不含保存文件或物理显示。两次跳转的间隔约 24 ms。图像分别与目标帧的颜色、播放位置及约 440 ms 后的参考截取核对。

| 场景 | 旧版正确 | 本版正确 | 中位耗时，ms | P95，ms |
| --- | ---: | ---: | ---: | ---: |
| 普通单跳 | 32 / 32 | 32 / 32 | 183.90 → 65.12 | 251.24 → 122.53 |
| 平滑单跳 | 32 / 32 | 32 / 32 | 181.91 → 66.97 | 190.28 → 129.94 |
| 普通连跳 | 27 / 32 | 32 / 32 | 本版 69.67 | 本版 118.03 |
| 平滑连跳 | 29 / 32 | 32 / 32 | 本版 61.61 | 本版 112.60 |

旧版连跳有 8 次误取中间画面，因此只列本版的连跳耗时。另用本版在可见或完全遮挡的窗口分别验证 24 和 60 fps。单跳 128 次、连跳 128 次均成功，两类中位耗时为 68.40 和 72.00 ms。另用相邻帧颜色变化的素材，各测 128 次从播放转为暂停和暂停时前进一步，全部正确，中位耗时 32.13 和 8.54 ms。再用单色区域连续步进 216 次，及更换三版旧库的 192 次基础读回，都取得预期的画面。单色区域检查只证明能取到对应色块。

快速改变目标 80 轮，及时撤销 400 个被取代的请求，最慢 6.65 ms。320 张最终截图都与实际落点一致。关键帧跳转的落点与指定值相差 0.730 至 0.855 秒，精确跳转没有测得偏差。另有 56 次取消、前进、继续、换源或切换显示等中断操作，54 次与正在取图的过程重合，未误交过期画面。暂停稳定期共 20 段、73.70 秒，未见多余绘制。

故意延迟 590、740 和 950 ms 的 16 次检查仍取得目标帧。将处理推迟 2,460 ms 时，8 次均在 2,002 至 2,055 ms 返回超时，没有交付旧图，恢复后可再次取图。未改变原有的两秒截止条件。

记录在 `seek-counterbalanced18/verified.json`、`checks/seeking-18.json`、`checks/marker-verification18.json`、`checks/step-comparison18.json`、`checks/quick-drag18.json`、`cancellations-settled18/report.json` 和 `seek-fault18/verification.json`。

### 窗口恢复和换源

以三段不同颜色的视频进行实际显示和首帧读回。解除遮挡时，先核对目标绘制编号及该次绘制的像素，再核对测试窗口图像。表内耗时从请求恢复到首次绘制的取样为止，不含屏幕合成时间。

| 恢复条件 | 首帧与窗口均正确 | 中位耗时，ms | 最长，ms |
| --- | ---: | ---: | ---: |
| 同为 160 × 90 像素的目标 | 16 / 16 | 7.98 | 20.60 |
| 常规窗口 | 8 / 8 | 23.37 | 56.56 |
| 保持暂停或逐帧操作 | 8 / 8 | 27.26 | 46.13 |
| 切换视频或平滑模式 | 16 / 16 | 11.92 | 68.84 |
| 换源后尽早请求显示 | 8 / 8 | 53.17 | 72.70 |
| 使用缺少后台消费扩展的旧库 | 8 / 8 | 5.78 | 15.31 |

在尽早请求显示的 8 轮中，从观察到载入状态到请求恢复只有 23.26 至 23.63 ms，其中 7 次早于应用读到播放重启事件，首次取样仍是新视频的绿色画面。不同输入、窗口尺寸和媒体库的样本不能直接当作速度对比。另在完全遮挡时取图，20 张播放中截图及 12 张暂停截图都与目标颜色一致，取图中位耗时分别为 25.88 和 10.26 ms。

记录见 `visual-meter18/`、`visual-swap18/`、`visual-swapExtra18/`、`visual-compat18/`、`checks/startup-swapExtra-18.json` 及 `presentation-shieldC18/covered-captures-16.json`。

### 短片丢帧与到达片尾

在 120 Hz 显示器上持续显示约 18 秒的本地片段，预热约 5 秒。片源均使用 VideoToolbox 解码。判定要求全程可见、实际绘制且解码和视频输出合计丢帧率小于 0.1%。4K60 短片约有 776 帧参与计算，丢一帧即超限。

| 持续可见，本版 | 普通模式 | 平滑模式 |
| --- | ---: | ---: |
| 720p H.264，间歇弹幕 | 5 / 5 | 5 / 5 |
| 4K60 HEVC，间歇弹幕 | 3 / 4 | 2 / 4 |
| 4K60 HEVC，空弹幕 | 未做此对照 | 0 / 4 |

720p 分别测 23.976、24、25、30、59.94 fps。10 次观察到的解码和输出丢帧均为 0，平滑模式每秒绘制 119.91 至 120.01 次。4K60 普通模式分别丢 0、0、1、0 帧。平滑模式间歇弹幕组丢 0、1、4、0 帧，空弹幕组丢 3、3、11、3 帧，均为 VO 丢帧。空弹幕也能复现，不能只归因于弹幕开销。对照的旧版另有 12 次，因其周期计数可能滞后，未用来计算丢帧改善幅度。见 `check-cadence18/checked.json` 和 `visible-hevc18/verified.json`。

在独立计时副本上，普通模式三次各有 1,080 帧。三次结束累计值为 2、847、46，与逐帧 VO 判丢匹配。最后一次周期读数是 40，诊断在结束时另读一次避免漏掉 6 帧。平滑模式另四次没有发生消费或交换超时，预热后可见两次各丢 4、5 帧，隐藏两次各丢 9、10 帧，均处于显示同步路径。后续丢帧和前述起播、关闭等待是不同问题。这些数字用来复核计数，不并入上表。见 `checks/perf-endpoints18/`。

另测 46 个不同窗口状态、音视频时长和 0.5 至 2 倍速的片尾。46 次都直接读到 EOF，后台交换均配平，播放结束后没有活动定时器或解码丢帧。末次采样相对预估结束时刻偏差为 −0.135 至 +0.585 秒。原始画质判定的 46 次失败照常保留，其中 44 次主动中断连续可见，另两次可见平滑播放分别丢了 5 和 6 帧。隐藏播放 4K60 两倍速时，普通和平滑分别丢 641 和 295 帧，音画时差绝对值峰值约为 1.43 和 0.31 秒。到达片尾不保证中途流畅。见 `presentation-run18/combined-tails-46.json`。

### 完全遮挡与过渡动画

46 组片尾测试中有 45 组通过严格的后台检查。原始 `tail-03-cover-smooth` 在按秒取样的首段多出 3 次窗口视频绘制和 8 次弹幕提交，后台时钟在这段时间有 6 对启动和停止，之后 7 个间隔均没有新增。这个失败保留在 `presentation-run18/offscreen-raw-46.json`。相同条件复测，取样期间窗口和弹幕计数均未增加。复测结果没有替换原始判定。

另用 8 个进程逐次记录 AppKit 遮挡通知。默认遮挡动画有 3 组，分别短暂恢复可见 6、5、6 次。关闭遮挡窗口的动画后，3 组都只发出一次遮挡通知。另 2 组主动来回切换，均观测到 5 次短暂可见。同步通知的下一轮主线程检查中，窗口可见性、展示状态和后台处理状态一致。普通模式主动切换的一组，在按通知分段的隐藏区间内还累计到 5 次绘制。

最初按距最后一次采样 0.15 秒划分观察区间，第一组提前进入片尾暂停，后台时钟已停，未满足“仍在后台播放”的检查。随后保留这条结果并按实测 EOF 分开复核。从最后一次遮挡通知后 0.4 秒至片尾前，8 组各有 7.6 至 8.2 秒稳定播放，期间窗口和弹幕计数均未增加。进入 EOF 时，2 组各额外绘制一帧，都没有新增弹幕提交或继续计时。见 `cover-events18/trace.json`。

### 后台开销与自动连播

用相同测试入口对比[后台绘制优化前的版本](#2026-12-27-普通播放与后台恢复)与本版。16 对测试均满足遮挡前可见、后台状态、采样间距、媒体进度和 EOF 要求，未剔除样本。取隐藏或遮挡后的第 1 至 8 秒，按每个版本和模式分别计算中位数。进程 CPU 以单核满载为 100%。GPU 忙时受整机其它活动影响，不能换算成整机功耗。

| 4K60 HEVC | 对数 | 进程 CPU | 整机 GPU 忙时 | 本版每秒处理视频帧次数 |
| --- | ---: | ---: | ---: | ---: |
| 普通隐藏 | 3 | 39.65% → 16.87% | 46.29% → 3.43% | 60.00 |
| 普通遮挡 | 3 | 36.96% → 17.70% | 44.71% → 0.36% | 60.00 |
| 平滑隐藏 | 3 | 42.55% → 17.42% | 47.79% → 3.21% | 116.29 |
| 平滑遮挡 | 3 | 41.85% → 18.45% | 44.50% → 0.07% | 117.24 |

测量区间内的窗口绘制和弹幕提交增量为 0。本版后台不再每帧画小图，但仍按时消费显示请求，保留恢复画面和截图能力。平滑模式两组的 VO 丢帧中位数仍各有 18 帧。另 4 对为 720p24 和 720p120 各 2 对。普通模式隐藏播放时，进程 CPU 中位数分别为 18.36% → 11.06% 和 44.36% → 22.51%。本节主动打断全程可见，均未计作通过画质检查。见 `presentation-run18/fair-calibrated-32.json`。

本地分段连播中，5 次按倒计时自动进入新段，均确认新段硬解和绘制，5 次取消后留在当前段。10 轮中包括 4 轮模拟最小化通知。普通和平滑模式各走 21 个连续检查点，包含暂停跳转、纯音频、20 次平滑开关、切换视频及独立音轨、12 次隐藏和恢复、取图、停止。两组在停止时累计绘制和跳过分别为 73 和 202 次、79 和 530 次，均已归还对应的交换。见 `presentation-next18b/`、`presentation-window18/`、`presentation-miniModel18/` 和 `presentation-transition18/`。

### 遮挡操作和普通帧通知

对较长的本地 4K60 视频，持续遮挡窗口约 20 秒，分别在遮挡中执行暂停、跳转、取图、切换纯音频及平滑模式等操作。11 组都在解除遮挡后继续播放，未卡在暂停状态。4 次取图均取得 3,840 × 2,160 的非空画面，用时 10.33 至 67.69 ms。涉及暂停和恢复的 4 组在遮挡操作期间有 1 至 5 次窗口绘制，所有组的遮挡取样期间均未新增弹幕提交。原始全程可见判定均为失败。见 `presentation-run18/actions-confirmed.json`。

单独在普通模式检查新帧通知到应用开始绘制的等待。把同一进程分为 5 秒一段，在原有定期驱动与额外唤醒之间交替。4 个进程分别使用间歇弹幕和空弹幕，交换开始时的开关顺序。统计 10 至 50 秒内的片段，去掉每段首尾 100 ms。仅计普通新帧、有效时间戳且已成功绘制的样本。16 对片段符合要求。下表给出各进程分位点的中位数和合计样本数。

| 普通 4K60 | 样本 | 中位数，ms | P95，ms | P99，ms | 等待至少一个 120 Hz 刷新间隔 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 定期驱动 | 4,609 | 6.080 | 9.295 | 9.941 | 607 |
| 同时启用新帧唤醒 | 4,606 | 0.090 | 0.170 | 0.340 | 0 |

这项测量不含解码、实际绘制、合成及面板显示，也不改变同步插帧的刷新时机。另一次空弹幕运行已写出播放完成和 3,601 条计时记录，但 Python 等待子进程退出时报错，缺少可靠退出码。该样本单独保留，按原条件重跑后才计入表格。合成的等待器测试复现了本机 Python 3.15 在回收进程与退出通知不同步时可能提前超时，未据此推定真实运行的退出码。见 `presentation-run18/epoch-verified-4.json` 和 `wake-off-epoch3-excluded.json`。

### 普通模式的倍速和高帧率

9 种本地短片与倍速组合各跑两对，交换前后版本的运行顺序。36 次均启用 VideoToolbox，均到达 EOF，解码丢帧均为 0。4K60 HEVC 两倍速的第二对未保持可见，两边都没有窗口绘制，该对不列入下表。表中只列本版满足可见性条件的 17 次。丢帧采用预热后至结束的 VO 累计增量，绘制频率和音画时差取媒体第 5.1 至 15.9 秒的样本。每格按两轮顺序列出，绘制频率没有扣除重绘。

| 片源 | 倍速 | VO 丢帧 | 每秒绘制次数 | 音画时差绝对值峰值，ms |
| --- | ---: | ---: | ---: | ---: |
| 1080p30 H.264 | 2 | 0、0 | 59.99、60.00 | 3.5、7.7 |
| 1080p60 HEVC | 2 | 1、3 | 119.845、119.643 | 5.4、2.7 |
| 4K60 HEVC | 1 | 0、0 | 60.00、60.00 | 5.8、6.7 |
| 4K60 H.264 | 1 | 0、1 | 60.00、59.91 | 10.7、4.5 |
| 4K60 HEVC | 1.5 | 8、3 | 88.985、89.573 | 15.7、5.1 |
| 4K60 HEVC | 2 | 643 | 9.26 | 713.9 |
| 4K60 H.264 | 2 | 569、1 | 12.33、120.00 | 1,968.4、3.6 |
| 4K120 HEVC | 1 | 20、22 | 118.30、119.34 | 2.2、0.4 |
| 4K120 H.264 | 1 | 1,171、592 | 10.08、73.77 | 2,036.6、173.4 |

本版原始判定 5/18 通过。旧版原始判定 4/18 通过，但起止计数曾使用周期快照，不能用两者的差推算改进幅度。4K60 两倍速和 4K120 的帧预算均约为 8.33 ms，即使没有解码丢帧也可能大量错过输出时机。详见[同步提交数据包的耗时](#两倍速失速和计数滞后)以及 `presentation-run18/speeds-36-confirmed.json`。

单独按原先的第二对顺序补测 4K60 HEVC 两倍速，两版都保持可见，均到达 EOF，显示与解码丢帧均为 0。本版每秒绘制约 120.00 次，音画时差绝对值峰值为 4.3 ms。与首对的 643 帧丢失差异很大，不能保证稳定播放。补测单列在 `pace-repeat18/pace-paired-2.json`，未用它替换原始结果。

### 连续关闭和闲置回收

常规运行连续开关 300 次，另开一个记录分配栈的进程执行 150 次。每 25 次检查一次，再加两组各自的初始、闲置和最终应答检查，共 24 个检查点。没有发现旧播放器残留。两组分别复用同一引擎 299、149 次。最后一次关闭后都等待了至少 95 秒，没有强制清空复用池。最终检查的旧播放器、视频表面、视频层及历史层引用数全部为 0。

| 常规运行 | RSS，MiB | Physical footprint，MiB | DefaultMalloc 活跃，MiB | 图形驻留，MiB |
| --- | ---: | ---: | ---: | ---: |
| 第 25 次 | 296.34 | 410.1 | 52.9 | 182.5 |
| 第 100 次 | 303.22 | 385.8 | 53.9 | 185.2 |
| 第 200 次 | 310.56 | 369.5 | 57.1 | 161.4 |
| 第 300 次 | 314.84 | 373.7 | 57.7 | 161.4 |
| 闲置约 47 秒 | 312.28 | 341.0 | 55.0 | 146.0 |
| 闲置约 95 秒 | 299.45 | 143.3 | 42.3 | 1.8 |

图形驻留取自 `IOAccelerator (graphics)`，各列不相加。第 25 至 300 次 RSS 增加 18.50 MiB，活跃分配增加 4.8 MiB。95 秒时 footprint 较第 300 次低 230.4 MiB。常规运行第一次闲置检查中，`leaks` 报告 4 个 80 字节的分配，合计 320 字节，95 秒时为 0。带分配栈的进程两次均为 0。

带栈进程第 25、150 次关闭时的堆快照各有 1 个 `PlayerModel`，`GLDFenceRec` 分别为 66、70 个。净增 4 个。修复同步对象前的[同类测量](#libmpv-同步对象和悬停回调)净增 2,120 个。带栈测量会改变分配和时序，不能凭分配大小推断另一进程报告的对象类型。结果见 `flow18-memory-checked.json`、`flow18-lifetimes-audit.json` 和 `flow18-stack-object-counts.json`。

另做一次 25 次开关的短测，不记录分配栈，在闲置和复用池到期后用 `leaks --noContent --outputGraph` 分别保存堆图。导出命令本身只写文件，首次检查因缺少计数未通过。重新对同两张图运行 `leaks` 的树形和列表输出，核对报告的地址和总数。第一次均报 5 个 80 字节分配。`heap` 将其列为 `non-object`，未获得具体类型。95 秒时报告 0 个，其中 2 个地址已不在分配表，另 3 个地址现为两项 SwiftUI `LocationBox` 和一项 `Swift.StringStorage`。不能从相同地址推定对象身份，也不能据此证明没有泄漏。见 `idle-objects18/summary.json` 和 `address-review.json`。

### 加载、暂停和恢复控制

在本地测试包中延迟开始加载，分别检查初次播放、重新加载、用户主动暂停和主动恢复。3 轮的界面暂停状态序列均为 `01`、`01`、`0101`、`1010`，其中 1 表示暂停。用户暂停、播放器仍可见的情形，加载阶段曾有 1 至 2 帧绘制。进入稳定观察期后，暂停状态下音频时间冻结，画面及弹幕计数不再增加。结果见 `nav-flow18/`。

独立 Debug 构建再测快速切换及等待恢复两种交互。快速操作采用两套时间偏移，每套分别测 4K60 普通播放、4K60 平滑播放和 1080p30 普通播放。96 次切换全部进入预期状态。42 对快速继续再暂停的间隔为 14.83 至 59.34 ms，后续暂停观察期无时间漂移、弹幕增量或重绘。另做 60 个较长的暂停恢复周期，全部在恢复后取得新增画面，媒体时间前进，解码丢帧为 0。

| 本地片源 | 周期 | 暂停附近 VO 丢帧 | 恢复附近 VO 丢帧 | 续播期间 VO 丢帧 |
| --- | ---: | ---: | ---: | ---: |
| 4K60 HEVC 普通 | 20 | 0 | 0 | 1 |
| 4K60 HEVC 平滑 | 20 | 1 | 3 | 4 |
| 1080p30 H.264 普通 | 20 | 0 | 0 | 0 |

各列按动作前后的采样时间划分，不能将所有掉帧都归因于按下暂停。这组数据见 `flow18-pause-report.json`。[早期构建](#暂停继续和持续期丢帧)在不同轮次波动明显，不用两次结果的差估算收益。

另在 45 秒操作脚本中验证暂停、恢复、切换纯音频、跳转、截图、调速及沉浸布局。纯音频期间的 3 个取样点绘制计数均为 296，媒体时钟倍率为 0.992。加速和恢复后分别测得 1.500、1.000 倍。该次全程有 3 帧显示丢失。随后 41 秒的 4K60 HEVC 测试开密集弹幕，切换沉浸布局并截图，共有 2 帧显示丢失。两次均无卡顿记录、解码丢帧或弹幕 GPU 错误。见 `playback-flow18/summary.json`。

### 4K 静帧截图的像素差异

对同一份 3,840 × 2,160、60 fps、BT.709 的重复画面短片，在普通窗口、小窗口、暂停和平滑模式分别取一张 PNG。先比较解码到 RGB24 后的 SHA-256。暂停和平滑模式与各自参考图一致，普通播放时的两种窗口尺寸均未通过严格的逐像素判定。两张新图互相一致，且与暂停参考图一致。每张与播放中参考图各有 57,215 个像素不同，约 0.69%，任一通道最大相差 1 个 8 位色阶。未查明原因，保留这两项失败。数据见本机 `checks/steady-capture18.json`。

本组另外 4 次播放包括普通截图、暂停截图、平滑截图和连续四次截图。均写出了预期数量的图片，观察窗口的 VO 丢帧增量均为 0。这些状态和像素检查回答不同问题。固定画面比对后没有再启动窗口，后续仅运行离线回归和不创建窗口的底层检查。旧版的连续播放一小时及实窗测试结果按原有版本记录。
