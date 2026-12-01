# 睡眠云端完整性检查

本文记录协议核对、合成测试和修复行为。真实响应、账号标识、Cookie、截图和逐日健康明细不放入仓库。

## 问题与定位方法

小米手机端显示了睡眠，但原始睡眠接口返回合法空列表时，旧版 HealthMi 会把历史区间记为完成。之后即使云端补齐数据，「继续回填」也可能跳过该区间。

必须分别核对三个环节：原始响应是否含会话及 `items` 分期、解析映射是否保留这些分期、HealthKit 是否写入并显示。后两步不能恢复服务器尚未返回的分期。手机本地显示不等于云端可读；日报与原始会话还可能先后到达。

调查时复用同一会话、固定账号区域和查询范围，保存脱离认证信息的响应在本机。分别比较原始接口、日报接口和最新记录接口；完成小米云同步后原样重查。若请求和会话不变而返回内容增加，说明变化发生在云端数据可见性，不能归因于解析修复或重新登录。

## 协议核对

| 用途 | 客户端路径 | 日期和分页 |
| --- | --- | --- |
| 原始会话 | `/app/v1/data/get_fitness_data_by_time` | `key=sleep`，`start_time/end_time` 秒，`next_key` |
| 日报 | `/app/v1/data/get_aggregated_fitness_data_by_time` | `tag=daily_report`、`key=sleep`；日期以当地年月日对应的 UTC 零点表示，秒级 `(start, end]`，`next_key` |
| 新版原始会话 | `/healthkit/v1/fitnessPoints/duration` | `key=sleep`，`startTime/endTime` 毫秒，`cursor` |
| 新版日报 | `/healthkit/v1/aggregateDatas/duration` | `tag=daily_report`、`key=sleep`；日报日期仍为秒，`cursor` |

更换路径或把所有时间统一乘以 1000 并不能保证补齐数据。新旧客户端路由需要使用各自参数及分页规则。当前修复保留已验证的旧接口，增加独立日报核对，没有迁移身份认证或登录流程。

小米公开的 [云服务 API](https://dev.mi.com/xiaomihyperos/documentation/detail?pId=2328) 使用 `hlthopen.io.mi.com`，与本项目客户端接口不是同一协议；不能把公开接口的参数和认证直接套过来。客户端结构还交叉参考了 [mifit 的协议核对](https://github.com/Jenwein/mifit/blob/main/notes/03-crosscheck-mi-health-lab.md) 和 [日报日期语义](https://github.com/Jenwein/mifit/blob/main/notes/06-daily-report-day-semantics.md)，并以实际请求验证，未复制其个人数据。

## 1.3.5 的处理

- 前台睡眠历史回填在原有宽范围及缺失日重查之后读取日报，沿用 200 页上限、游标循环保护和严格响应校验。
- 日报为正但原始会话缺失，或日报声明的深睡、浅睡、REM 时长明显超过已有分期时，该区间报错、保持待重试。验证发生在 HealthKit 写入与完成进度保存之前。
- 分期覆盖按区间并集合计，重复片段不能增加覆盖。每种阶段允许一分钟的汇总取整差，但完全缺失的阶段不能通过。
- 日报的会话起止时间是绝对秒值，不再次应用 `timezone` 偏移。真实无分期小睡只要有对应原始会话，仍可完成。若两套接口均为空，没有依据宣称缺失。
- 日报只有阶段总时长，不能用来伪造分期时间轴。失败不会删除原有健康数据；有效原始数据仍可供同轮 HRV、呼吸率使用。
- 进度文件升级至版本 6；版本 3–5 只重新核对主动选择范围内的旧睡眠记录，版本 2 保留原有睡眠衍生类型迁移，版本 1 保留原有全面重验行为。日常增量游标与其他来源保护不变。
- 日报请求计入网络请求及页数，不混入待映射的原始行计数。后台增量不增加日报查询。

## 回归覆盖与验证边界

`tools/sync-diagnostic/AppPullCheck.swift` 用合成响应验证请求签名、秒级日报日期边界、夏令时日期、完整分页、第二页失败、空原始数据与非空日报、概要缺分期、重复半段、正常小睡、范围外日报、失败不提交进度以及版本 5 迁移。

`tools/virtual-sync/engine/Scenarios.swift` 调用生产同步与替换方法，验证缺失检查早于 HealthKit 存储操作、缺失数据到达后可以重试、同轮其他类型仍复用原始数据，以及后台不扩大任务。`HealthMiTests/BackfillTests.swift` 检查版本 3、4、5 迁移后只有睡眠重新开放。

本地命令与 CI 日志可核对测试结果：

```sh
python3 tools/sync-diagnostic/build.py --iphone-pull-test /tmp/HealthMiAppPullCheck
/tmp/HealthMiAppPullCheck
python3 tools/virtual-sync/run.py --suite engine
python3 tools/virtual-sync/run.py --suite app
```

虚拟场景标准运行器要求 Swift 6；仅有 Swift 5.10 的 Mac 可用 `prepare.py` 输出相同生产代码并以 Swift 5 模式检查，Swift 6 并发检查与 iOS XCTest 由 CI 执行。模拟测试不等于真机 HealthKit 写入验证。云同步完成后，可在现有 App 选择漏数日并开启「重新检查已完成日期」验证；无需靠重登小米账号刷新历史进度。
