# HealthMi 睡眠漏同步与全天卧床圆盘交接

## 从哪里继续

工作分支为 `fany17/HealthMi` 的 `codex/fix-sync-completeness`。最近交付的 App 是 **1.3.2（5），源码提交 `58e2e54`**。交接时 fork 的 `main` 在 `5817a25`，此前手机曾安装 `750b9ea`。判断真机行为前先核对实际安装的构建及小米区域。PC 可以做源码对照和离线回放，iOS 原生测试及未签名 IPA 沿用 GitHub Actions。已有 Mac 诊断包支持 macOS 12、Intel 和 Apple 芯片。[代码基线](https://github.com/fany17/HealthMi/tree/58e2e54) · [iOS 构建与测试](https://github.com/fany17/HealthMi/actions/runs/46483043599) · [Mac 构建与测试](https://github.com/fany17/HealthMi/actions/runs/46483025633)

用户看到小米运动健康月视图有目标日的睡眠评分，但在 Apple「健康 → 睡眠 → 显示所有数据」里找不到当晚来自 HealthMi 的记录。月视图证实小米 App 展示了汇总，当天的云端接口是否返回卧床区间和分期仍待核对。此前报告另记录过短窗口完整返回空列表、长窗口只覆盖部分起床日及部分会话只有概要的现象。**合成数据已复现版本回归，目标手机的根因尚未证实。** [此前的取数证据及边界](https://github.com/fany17/HealthMi/blob/58e2e54/docs/BACKFILL_PULL_DIAGNOSIS.md#L15)

## 已完成的公开版本对照

上游是 `ShawnDiego/HealthMi`。首发 1.0.0 的根提交为 `37408d0`，使用 `get_fitness_data_by_time` 查询 `key=sleep`，逐条解析并映射。上游 1.1 的 `a9c4de4` 以及 fork 的 `750b9ea`、`5817a25` 也逐条映射。首版的强制回填在保存前删除找到的旧样本，比较旧版本时应在内存重放，手机保留现有安装。[首发提交](https://github.com/ShawnDiego/HealthMi/commit/37408d0bc1a5f20ff34244af96e337a631a25f57) · [首版睡眠分支](https://github.com/ShawnDiego/HealthMi/blob/37408d0/HealthMi/Sync/SyncEngine.swift#L127) · [首版回填写入](https://github.com/ShawnDiego/HealthMi/blob/37408d0/HealthMi/Sync/SyncEngine.swift#L70)

用 Swift 6.0.3 给七个提交分别重放了九组合成输入。用各版的解析器、模型、睡眠映射方法及同步引擎从取得原始行到映射的代码，以轻量类型代替 HealthKit 样本。表中数字为写入前目标日可映射的不同睡着分期数，卧床和清醒另计。这次未连接真实账号或真机 HealthKit。

| 相同的输入 | 首发、上游 1.1、`750b9ea`、fork main | `73a2bab`、`d3cf84d` | `58e2e54` |
| --- | ---: | ---: | ---: |
| 同日起床的两次不相交睡眠，来源标识和云端条目时间相同 | 2 | 1 | 1 |
| 来源标识和条目时间相同，两次睡眠的起床日不同，较长的那次在前一天结束 | 1 | 0 | 0 |
| 两次不相交睡眠的云端条目时间不同 | 2 | 2 | 2 |
| 两个有效分期中夹一个空值 | 0 | 0 | 2 |
| 单个 12 秒的有效分期 | 0 | 1 | 1 |
| 有分期及起床时间，缺少所有已识别的就寝时间字段 | 0 | 0 | 0 |

**第一处差异在会话合并。** App 用来源标识 `sid` 和云端条目时间 `item.time` 构造 `sleepId`。自 `73a2bab` 起，相同标识内优先选择已覆盖分期秒数最多的快照，其他快照中落在首选会话边界外的分期会被舍弃。到 `58e2e54`，App 先对包含相邻日的返回做合并，再按起床日筛选。在第二个样例中，两条输入都被解析，但最终连卧床也映射出 **0 条**，调换输入顺序结果相同。真实接口是否把独立睡眠或不同修订放在同一键下，需在本机核实。修复时还要检查卧床样本标识和旧样本匹配，单独调换过滤顺序解决不了同日午睡的标识碰撞。[会话标识](https://github.com/fany17/HealthMi/blob/58e2e54/HealthMi/MiFitness/MiParser.swift#L86) · [引入合并的提交](https://github.com/fany17/HealthMi/commit/73a2babe14aac768a05d5ab2f11ad028e17d173b) · [合并规则](https://github.com/fany17/HealthMi/blob/58e2e54/HealthMi/MiFitness/MiModels.swift#L63) · [App 筛选顺序](https://github.com/fany17/HealthMi/blob/58e2e54/HealthMi/Sync/SyncEngine.swift#L208) · [卧床与分期标识](https://github.com/fany17/HealthMi/blob/58e2e54/HealthMi/Health/TypeMapper.swift#L143)

**Mac 诊断工具在同样的输入上也会报出不同结果。** 它先按会话是否与目标日期相交筛选，再合并。上述跨起床日样例，Mac 报告目标日起床 1 条、映射 1 段、本批唯一 1 段，iPhone 分支却得到 0 条。因此，Mac 显示“映射成功”仍可能是 iPhone 写入前的损失。现有 `--compare-date` 比较按云端条目时间切片的长短查询结果，不能代替相同原始行的版本回放。[Mac 日期筛选](https://github.com/fany17/HealthMi/blob/58e2e54/tools/sync-diagnostic/Diagnosis.swift#L211) · [Mac 合并](https://github.com/fany17/HealthMi/blob/58e2e54/tools/sync-diagnostic/Diagnosis.swift#L247) · [长短范围输出](https://github.com/fany17/HealthMi/blob/58e2e54/tools/sync-diagnostic/Main.swift#L64)

### 重建最小样例

取虚构起床日的区域零点为 T。两条记录都用 `sid="fixture"`、`time=T`，各含一段覆盖自身起止的有效分期。第一条取 `bedtime=T−32400`、`wake_up_time=T−3600`、状态 2。第二条取 `bedtime=T−900`、`wake_up_time=T+1800`、状态 4。分期起止分别填入 `items[].start_time` 和 `end_time`。第一条在前一天结束，第二条在目标日起床。另做同日夜睡加午睡、不同键、完全重复、输入倒序四个对照。

## 最简单的真机取证路线

1. **用户只选一晚。** 为已登录的 HealthMi 提供「只检查这晚睡眠」，或为本机诊断工具提供同等入口。用户在自己的设备上复用已有会话，必要时在小米官方界面登录。显示区域、起床日及实际查询的相邻日期，仅请求 `sleep`。完成后可一键复制计数摘要。当前 Mac 工具默认还查普通及静息心率，这个睡眠专用入口有待实现。真实睡眠原文、账号凭据、Cookie 和 Token 留在本人设备，GitHub 只使用合成数据。
2. **同一份响应跑两遍。** 在内存保留本次分页结果，记录是否到达末页。用同一份输入运行公开首版逐条映射和当前 iPhone 的完整合并、日期筛选。输出目标日起床会话数、合并前后数量、同键但不相交的组数、被舍弃的目标日会话数，以及卧床、清醒、睡着分期数。区分合法空列表、概要、缺少时间、无效区间、失败和取消。只读检查不写 HealthKit 或回填进度。若短范围没有匹配记录，而小米 App 有，再由用户选择是否允许查询更长窗口，在同一服务会话比较同日起床的切片。
3. **按首次丢失的位置处理。** 完整查询后两个窗口都没有目标夜，先核对区域、账号是否一致、分页及小米 App 同日是否有详细时间线。结论限于所测接口。原始行含目标分期但两版都解析不出会话，查字段形态、时间单位和备用时间。首版有、当前版在合并或筛选后归零，查会话身份、快照修订和起床日。若 iPhone 映射已有目标样本，再查写入。
4. **需要时只做一次解锁状态下的单日回填。** 在同一轮中记录睡眠分段是否被进度表跳过、实际查询范围、完全相同的本 App 旧样本数、为保护旧分期而跳过的数量、计划写入数和系统保存结果。随后按 HealthMi 来源和完整跨夜时间范围读回。核对睡眠写权限、重签后的应用标识及系统错误码。读回空本身不能判定读权限被拒。Apple「健康」已有样本而界面仍空时，再查趋势读回错误和日期归属。[回填进度](https://github.com/fany17/HealthMi/blob/58e2e54/HealthMi/Sync/BackfillProgressStore.swift#L59) · [写入计划](https://github.com/fany17/HealthMi/blob/58e2e54/HealthMi/Health/HealthWriter.swift#L125) · [趋势读回](https://github.com/fany17/HealthMi/blob/58e2e54/HealthMi/Health/HealthKitReader.swift#L66)

## 可视化需求与验收

- **24 小时卧床圆盘。** 首页提供日期选择，零点在正上方，按顺时针设置 0、6、12、18 时刻度。外圈按标明的时区显示该自然日所有可读卧床区间，包括夜间、白天、午睡和多次卧床，空档保持可见。内圈区分清醒、核心、深睡、REM 和未细分睡眠。仅有卧床时照常画外圈，有分期但没有卧床时照常画内圈。注明数据来源，重叠卧床按时间并集合计，卧床时长与睡着时长分别展示。
- **日期和可读性。** 自然日圆盘在午夜裁切，详情可查看整次跨夜区间。按起床日统计的趋势另行标注。夏令时切换日按实际 23 或 25 小时计算，重复钟点能辨认。首页突出圆盘和当天数值，保留同步入口。空数据用明确状态替代大片空白，配图例、文字时段、动态字号和 VoiceOver 说明。[DashboardView](https://github.com/fany17/HealthMi/blob/58e2e54/HealthMi/App/DashboardView.swift) · [DayDetailView](https://github.com/fany17/HealthMi/blob/58e2e54/HealthMi/App/DayDetailView.swift) · [HealthKitReader](https://github.com/fany17/HealthMi/blob/58e2e54/HealthMi/Health/HealthKitReader.swift)
- **完成判据。** 对同一批原始行，Mac 与 iPhone 给出一致的当前版计数。合成回归覆盖同键独立会话、完整及部分修订、重复回填、跨午夜、午睡、短分期、仅卧床和时钟变更。在一个失败夜和一个可用对照夜上，每个有依据的目标区间都能追到已存样本或具体跳过原因。重复回填不产生重复，其他来源、范围外记录与增量游标得到保护。界面截图使用虚构数据。1.3.2 已通过的 78 项原生测试、73 个虚拟同步场景及 22 项模拟取数检查可作回归基线。

本次交接完成了版本对照和方案。睡眠专用授权入口、会话合并修复、全天圆盘及目标手机上的验证均待实现或执行。
