# HealthMi

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)

把小米运动健康（Mi Fitness）云端的健康数据，写入 Apple 健康（HealthKit）的纯 iOS App。

## 功能特性

- **9 类数据同步**：日常活动（步数/距离/卡路里）、心率（含静息）、睡眠（含分期）、血氧、呼吸频率、心率变异性、体重/体脂/BMI/肌肉量/基础代谢、运动记录（含心率）、压力
- **多区域支持**：中国大陆 / 俄罗斯 / 欧洲 / 国际 / 新加坡 / 美国，自动适配 API 域名和时区
- **增量同步 + 回填**：按类型独立记录游标；7/30/90/全部及自选日期回填自动按月分批，超限拆成周/天，按账号和区域记住已完成日期，中断后续传；回填不改变增量游标
- **后台自动同步**：可开关的 `BGAppRefreshTask` 增量同步，目标间隔一小时，实际时间由 iOS 决定；保留失败原因和本机运行指标
- **Swift Charts 趋势图**：7 天步数/心率/睡眠/HRV 趋势可视化
- **每日详情页**：点击趋势图中任一天查看当日全部数据 + 压力记录
- **同步历史日志**：持久化每次同步的结果（成功/失败/拉取数/新增数），自动裁剪 200 条
- **数据导出**：一键导出最近 7 天每日数据为 CSV，通过系统分享面板发送
- **快捷指令**：通过 Siri 或快捷指令触发同步（"同步 HealthMi 健康数据"）
- **压力数据展示**：从小米云端读取 stress key，存入 App 内 SwiftData 展示（HealthKit 无对应类型）
- **WebView 登录**：App 内 WKWebView 登录小米账号页面，自动捕获 Cookie

## 原理

`HealthMi` 用 Swift 重新实现了已验证的开源工具 [mi-fitness-mcp-cn](tools/mi-fitness-mcp-cn) 的取数逻辑：

1. **登录**：用小米账号 `userId` / `passToken`（account.xiaomi.com 的 Cookie）经 `serviceLogin` 换取 `ssecurity` 与会话 Cookie；
2. **签名请求**：每个请求用 `signed_nonce = SHA256(ssecurity||nonce)` 做 RC4 加密 + SHA1 签名，调用 `hlth.io.mi.com` 的 `get_fitness_data_by_time` / `get_sport_records_by_time`；
3. **数据映射**：步数/距离/卡路里、心率（含静息）、睡眠（含分期）、血氧、呼吸频率、心率变异性、体重/体脂/BMI/肌肉量/基础代谢、运动记录、压力 → HealthKit 类型（压力无对应类型，存 App 内）；
4. **幂等写入**：每个样本带 `HKMetadataKeyExternalUUID`，按类型+时间区间查重后**一次批量保存**（复刻 [healthloom.app](https://github.com/wpowiertowski/healthloom.app) 的 `HealthKitWriter` 模式）。

## 数据映射

| 小米数据 | Apple Health 类型 | 换算 |
|---|---|---|
| 步数 | `stepCount` | count |
| 距离 | `distanceWalkingRunning` | m |
| 活动卡路里 | `activeEnergyBurned` | kcal |
| 心率采样 / 静息 | `heartRate` / `restingHeartRate` | count/min |
| 睡眠 | `sleepAnalysis` | inBed + 分期（awake / AsleepCore / AsleepDeep / AsleepREM），不写整晚 asleep 聚合 |
| 血氧 | `oxygenSaturation` | **百分比 → 分数**（98% → 0.98） |
| 呼吸频率（睡眠均値） | `respiratoryRate` | count/min |
| 心率变异性（睡眠 HRV） | `heartRateVariabilitySDNN` | ms |
| 体重 / 体脂 / BMI / 肌肉量 / 基础代谢 | `bodyMass` / `bodyFatPercentage` / `bodyMassIndex` / `leanBodyMass` / `basalEnergyBurned` | 体脂百分比 → 分数 |
| 运动 | `HKWorkout` | 关键词映射 `HKWorkoutActivityType`，关联平均/最大心率样本 |
| 压力 | App 内 SwiftData 展示 | HealthKit 无对应类型，存 App 内不写入 HealthKit |

> abnormal_heart_beat 暂无 HealthKit 对应类型，未纳入（数据仍可从小米云端读到）。

## 目录结构

```
project.yml          XcodeGen 工程定义（改配置后 xcodegen generate 重新生成）
HealthMi/
  App/               入口、引导、主界面、Keychain 凭据、App 状态
    DataExporter      CSV 数据导出
    DayDetailView     每日详情页
    SyncHistoryView   同步历史日志
    SyncIntent        App Intents / 快捷指令
    TrendChartView    Swift Charts 趋势图
  MiFitness/         小米云 API 的 Swift 移植（Crypto/Session/API/Models/Parser/Region）
  Health/            HealthKit 授权、幂等写入器、数据映射、读取器
  Sync/              同步引擎、SwiftData 游标、后台任务、压力存储、日志、迁移
  Support/           Info.plist、HealthKit entitlement、通知管理、统一日志
  Resources/         资源（AppIcon 等）
HealthMiTests/       加密向量 / 解析 / 映射 / 引擎 / 游标 / 日期边界 / 分页 / 后台生命周期单测
tools/               已验证的 Python 参考实现（mi-fitness-mcp-cn）
```

## 前置条件

- Xcode 16+（Swift 6.0）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）
- iOS 17.0+（部署目标）
- 真机签名与描述文件需支持 HealthKit；不能把任意免费侧载工具视为已验证方案，详见 [Mac 交接](docs/MAC_HANDOFF.md)

## 构建与测试

```bash
# 生成工程（首次或改 project.yml 后）
xcodegen generate

# 编译（iOS 模拟器）
xcodebuild -project HealthMi.xcodeproj -scheme HealthMi \
  -destination 'generic/platform=iOS Simulator' build

# 运行单测（对某一台已创建的模拟器）
xcodebuild -project HealthMi.xcodeproj -scheme HealthMi \
  -destination 'platform=iOS Simulator,name=iPhone 17' test

# 真机构建（需自己的开发团队）
xcodebuild -project HealthMi.xcodeproj -scheme HealthMi \
  -destination 'platform=iOS,id=<设备UDID>' \
  DEVELOPMENT_TEAM=<团队ID> -allowProvisioningUpdates build
```

## 使用

1. 首次打开 App，通过 WebView 登录小米账号，或手动输入 `userId` / `passToken`；
2. 同意 HealthKit 读写权限；
3. 在账号区域选择所在区域（默认中国大陆）；
4. 在前台点「立即增量同步」完成首次同步（默认最近 30 天）；历史范围在「重新回填历史」选择；
5. 之后在「健康」App 里即可看到小米设备的数据；
6. 日常使用：手动同步，或打开「自动增量同步」开关（默认关闭）；
7. 在趋势区域查看 7 天图表，点击某天进入每日详情；
8. 点击导航栏时钟图标查看同步历史日志；
9. 数据导出区域可导出 CSV。

## 注意事项

- **非官方接口**：本项目通过小米**非官方私有 API**（`account.xiaomi.com` / `hlth.io.mi.com`）读取数据，非小米官方产品，接口随时可能变更或失效；请自行评估使用风险，勿高频请求。`passToken` 等同账号凭证，请妥善保管，本项目仅在设备本地 Keychain 中保存，不会上传。
- **passToken 有效期短**：过期后同步会报「登录被拒绝（code=70016）」，重新登录 account.xiaomi.com 复制新 token 更新即可。
- **HealthKit 仅 iOS 可用**：原生 macOS App 无法写 HealthKit（需 Mac Catalyst + entitlement），因此本方案做成纯 iOS。
- **后台同步**：使用 `BGAppRefreshTask`，最早目标间隔一小时，执行时间由系统决定，需真机验证。后台只处理已有游标的增量数据，不启动首次或全部回填。用户从多任务划掉 App 后后台任务不触发，直到再次打开 App。
- **真机部署**：首次部署需配置自己的开发团队与有效 HealthKit 签名；已有安装请使用相同团队和最终 Bundle ID 覆盖安装，见 [交接说明](docs/MAC_HANDOFF.md)。
- **运动记录**：用 `HKWorkoutBuilder` 构建（iOS 17 起旧 `HKWorkout` 构造器已废弃）；关联平均/最大心率样本（不与日总计重复计数）；不关联能量/距离样本，避免与每日活动总量重复计算。
- **压力数据**：从小米云端读取 stress key，存入 App 内 SwiftData 展示（不写入 HealthKit，因其无对应类型）。
- **API 健壮性**：前台对部分临时网络错误、429/5xx 最多重试 3 次；后台不在本轮重试，交给后续系统调度，分页请求间 200ms 间隔避免限流，认证错误（code=70016）不重试。

## 回填范围与运行指标

1.3.1 会重新核对用户主动选择的旧版回填区间。遇到异常响应、分页提前中断或保存失败，该分段下次继续。回填按来源及样本标识匹配。云端只返回卧床概要、部分分期或漏回午睡时保留已有详细睡眠。前台增量也可接收完整分期修订，保留不足 30 秒的有效分期及同秒不同数值的心率。

HealthMi 的睡眠趋势按可匹配会话的起床日统计，重叠分钟只计一次。后台遇到取消时，下一轮从上次尝试类型的后面开始。同步历史并列显示已解析页原始条目、已完成部分的映射和写入数、回填分段数及本轮失败原因。

首次导入全部历史：在「重新回填历史」选「全部（最近 3650 天）」，点击「开始／继续分批回填」。按区域日历月处理，超过单次查询 200 页上限时自动拆成最多 7 天，再拆成单日；单日仍超限则报错，不提高上限，不绕过游标循环保护。日期包含两端，欧洲/美国遵循当地夏令时。不会估算未知的页数、百分比或剩余耗时。

成功查询并完成写入的旧日期（包括确实无记录的日期）按账号、区域、类型独立记住。失败、取消或重启后重新点击会继续未完成日期；今天和昨天仍重查以补迟到数据。进度依据查询和写入结果，不通过 Apple 健康中是否存在样本猜测完整性。1.3.0 及更早版本的完成记录需要重新核对所选区间；保留去重、完整跨日睡眠和其他来源保护。「重新检查已完成日期」可重新处理选中范围，适合补更早迟到数据或恢复手动删除的历史；确认后自动关闭，下一次默认续传。

大范围回填仅在前台执行，请保持 App 打开；系统挂起或终止后可手动继续，不能保证离开 App 后持续导入。回填进度原子写入本机独立文件，只有账号/区域散列标识、类型和完成日期，不含明文账号、Token 或健康数值，也不上传。日常增量游标和已有数据格式保持不变。

后台不刷新趋势统计，不请求健康授权。断网、锁屏、认证过期、取消或保存失败时保留未完成类型的进度。同步历史显示最近 50 轮的非敏感耗时及请求计数，仅保存在本机。HealthKit 保存后清理失败可能暂留重复，需重跑同范围回填。

## 测试说明

`MiCryptoTests` 使用 `tools/mi-fitness-mcp-cn`（已验证的 Python 实现）作为"预言机"生成固定向量，保证 Swift 移植的 RC4/签名算法与 Python 逐字节一致，不依赖网络。`SyncEngineTests` 验证窗口计算逻辑（首次/增量/回填），`SyncStateStoreTests` 验证游标记录与清除，`SyncDateRangeTests` 验证区域日期和夏令时，`MiPaginationTests` 验证 200 页/游标保护与取消，`BackgroundRunControllerTests` 验证完成回调。可选的真实 API 集成测试需要提供有效凭据，未包含在默认单测中。

`BackfillTests` 验证月/周/日拆分、闰日与夏令时、进度持久化和隔离、空响应、强制复查、取消及存储失败；离线 App/Engine 场景验证实际同步入口的续传、游标不变、互斥和跨月睡眠保护。

## 许可证

本项目以 **Apache License 2.0** 开源，详见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。

内置参考工具 [mi-fitness-mcp-cn](tools/mi-fitness-mcp-cn) 使用 **MIT License** 发布（Copyright © 2026 Aleksej Kubulashvili），详见 [tools/mi-fitness-mcp-cn/LICENSE](tools/mi-fitness-mcp-cn/LICENSE)。

## 更新日志

详见 [CHANGELOG.md](CHANGELOG.md)。
