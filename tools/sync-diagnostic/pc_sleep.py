"""Local Windows sleep-only check. Requires playwright, httpx, pydantic and Edge.
Run with --date YYYY-MM-DD. Add --month to compare the full calendar month.
"""
import argparse
import asyncio
import base64
import calendar
import json
import sys
from collections import Counter
from datetime import date, datetime, time, timedelta
from pathlib import Path
from urllib.parse import urljoin, urlsplit
from zoneinfo import ZoneInfo

import httpx
from playwright.async_api import Error as BrowserError, async_playwright

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "mi-fitness-mcp-cn" / "src"))
from mi_fitness_mcp.adapters.mi_fitness_cloud import MiFitnessAuthenticationError, MiFitnessCloudAdapter

LOGIN = "https://account.xiaomi.com/pass/serviceLogin?sid=miothealth"
SERVICE = "/app/v1/data/get_fitness_data_by_time"
ZONES = dict(cn="Asia/Shanghai", us="America/Los_Angeles", de="Europe/Berlin",
             i2="Asia/Singapore", sg="Asia/Singapore", ru="Europe/Moscow")
COOKIE_NAMES = {"serviceToken", "miothealth_serviceToken", "yetAnotherServiceToken",
                "userId", "cUserId", "miothealth_slh", "miothealth_ph"}


class CheckError(Exception):
    """Only caller-authored, shareable messages."""


class ExpiredService(CheckError):
    pass


class ServiceCache:
    """The region's last issued health-service session, protected by Windows."""
    def __init__(self, region):
        self.service = "HealthMi.PC.Sleep." + region
        try:
            from keyring.backends.Windows import WinVaultKeyring
            self.vault = WinVaultKeyring()
            self.vault.persist = "local machine"
        except (ImportError, NameError):
            self.vault = None

    def load(self):
        if self.vault is not None:
            try:
                raw = self.vault.get_password(self.service, "service-session")
                if raw:
                    secret, cookies = json.loads(raw)
                    secret = base64.b64decode(secret, validate=True)
                    if secret and isinstance(cookies, str) and cookies:
                        return secret, cookies
            except Exception:
                print("无法读取本机运动健康服务会话。", flush=True)
        return None

    def save(self, secret, cookies):
        if self.vault is not None:
            try:
                record = json.dumps([base64.b64encode(secret).decode("ascii"), cookies])
                self.vault.set_password(self.service, "service-session", record)
                print("已在 Windows 凭据管理器保存本区域的运动健康服务会话。", flush=True)
                return
            except Exception:
                pass
        print("本次可继续查询，Windows 凭据管理器未保存服务会话。", flush=True)


def trusted(url):
    try:
        parsed = urlsplit(url)
        host = parsed.hostname or ""
        port = parsed.port
    except ValueError:
        return False
    return (parsed.scheme == "https" and port in (None, 443)
            and parsed.username is None and parsed.password is None
            and any(host == domain or host.endswith("." + domain) for domain in ("mi.com", "xiaomi.com")))


async def sign_in():
    # An isolated browser context is owned by this check. Only the scoped health
    # grant leaves it. The user's everyday browser profiles are never opened.
    async with async_playwright() as pw:
        browser = await pw.chromium.launch(channel="msedge", headless=False)
        try:
            context = await browser.new_context(locale="zh-CN")
            page = await context.new_page()
            navigation = 0
            def page_loaded(*_):
                nonlocal navigation
                navigation += 1
            page.on("domcontentloaded", page_loaded)
            await page.goto(LOGIN, wait_until="domcontentloaded", timeout=60000)
            print("等待本人在新窗口完成小米官方登录。", flush=True)
            attempt = 0
            next_check = 0.0
            last_state = None
            last_notice = None
            opened_verification = False
            while not page.is_closed():
                cookies = {c["name"]: c["value"] for c in await context.cookies([LOGIN])
                           if c["domain"].lower().lstrip(".") == "account.xiaomi.com"
                           and c["name"] in {"userId", "passToken"} and c["value"]}
                state = (cookies.get("userId"), cookies.get("passToken"), navigation)
                if state != last_state:
                    attempt, next_check, last_state = 0, 0.0, state
                now = asyncio.get_running_loop().time()
                if len(cookies) == 2 and now >= next_check and attempt < 4:
                    attempt += 1
                    verification = None
                    try:
                        # Use the same isolated service-login request as the native
                        # client. Account cookies go only to Xiaomi's account host.
                        async with httpx.AsyncClient(timeout=15, follow_redirects=False, cookies=cookies) as exchange:
                            response = await exchange.get(LOGIN + "&_json=true")
                            grant, verification, notice = grant_status(response.status_code, response.text)
                        if grant:
                            print("已取得运动健康服务授权，开始只读查询。", flush=True)
                            return grant
                    except (BrowserError, httpx.RequestError):
                        if page.is_closed():
                            break
                        notice = "运动健康登录请求未完成"
                    if notice != last_notice or attempt == 4:
                        print(notice + "。已保留登录窗口，如有验证提示请完成，成功页可刷新一次重试。", flush=True)
                        last_notice = notice
                    if verification and not opened_verification:
                        opened_verification = True
                        try:
                            await page.goto(verification, wait_until="commit", timeout=60000)
                        except BrowserError:
                            if not page.is_closed():
                                print("小米验证页面未能打开，可在当前窗口刷新重试。", flush=True)
                    next_check = asyncio.get_running_loop().time() + (3, 10, 30, 60)[attempt - 1]
                await asyncio.sleep(1)
            raise CheckError("本人关闭了登录窗口，未查询")
        finally:
            await browser.close()


def grant_status(status, body):
    """Return a scoped grant or a local status. Never log account fields or URLs."""
    prefix = "&&&START&&&"
    body = body.strip()
    if status != 200:
        return None, None, f"运动健康登录 HTTP {status}"
    try:
        data = json.loads(body[len(prefix):]) if body.startswith(prefix) else None
    except ValueError:
        data = None
    if not isinstance(data, dict):
        return None, None, "小米尚未返回可解析的服务授权"
    verification = data.get("notificationUrl")
    if not isinstance(verification, str) or not trusted(verification):
        verification = None
    code = data.get("code")
    if code is not None and str(code) != "0":
        safe_code = str(code) if type(code) in (str, int) and str(code).lstrip("-").isdigit() and len(str(code)) < 12 else "未知"
        return None, verification, f"运动健康服务状态码 {safe_code}"
    encoded, location = data.get("ssecurity"), data.get("location")
    if isinstance(encoded, str) and isinstance(location, str) and trusted(location):
        try:
            secret = base64.b64decode(encoded, validate=True)
        except ValueError:
            secret = b""
        if secret:
            return (secret, location), None, ""
    return None, verification, ("运动健康授权未就绪（密钥" + ("已返回" if encoded else "缺失")
                                + "，回调" + ("有效" if isinstance(location, str) and trusted(location) else "缺失或无效") + "）")


async def service_login(client, location):
    for _ in range(6):
        if not trusted(location):
            raise CheckError("服务登录目的地址无效")
        response = await client.get(location, follow_redirects=False)
        if response.is_redirect and response.headers.get("location"):
            location = urljoin(location, response.headers["location"])
            continue
        if not response.is_success:
            raise CheckError(f"服务登录 HTTP {response.status_code}")
        cookies = {c.name: c.value for c in client.cookies.jar if c.name in COOKIE_NAMES and c.value}
        if not ({"serviceToken", "miothealth_serviceToken"} & cookies.keys()):
            raise CheckError("小米未发放运动健康服务会话")
        return "; ".join(f"{k}={v}" for k, v in cookies.items())
    raise CheckError("服务登录跳转次数超限")


def payload(row):
    obj = row.get("value")
    if isinstance(obj, str):
        obj = json.loads(obj)
    if not isinstance(obj, dict):
        raise CheckError("云端行缺少可解析的 value 对象")
    return obj


async def read_sleep(adapter, first, after, zone):
    def epoch(d):
        return int(datetime.combine(d, time.min, zone).timestamp())

    target = "https://hlth.io.mi.com" if adapter.region == "cn" else f"https://{adapter.region}.hlth.io.mi.com"
    params = dict(start_time=epoch(first), end_time=epoch(after) - 1, key="sleep")
    rows, seen = [], set()
    for page in range(1, 201):
        try:
            result = await adapter._request(target, SERVICE, params)
        except Exception as exc:
            cause = exc
            while cause is not None:
                if isinstance(cause, MiFitnessAuthenticationError) or (
                    isinstance(cause, httpx.HTTPStatusError) and cause.response.status_code in (401, 403)
                ):
                    raise ExpiredService("小米已拒绝当前运动健康服务会话") from None
                cause = cause.__cause__
            raise CheckError(f"睡眠查询第 {page} 页失败（{type(exc).__name__}），未确认末页") from None
        if not isinstance(result, dict):
            raise CheckError(f"睡眠查询第 {page} 页没有结果对象")
        part = result.get("data_list")
        if not isinstance(part, list) or not all(isinstance(row, dict) for row in part):
            raise CheckError(f"第 {page} 页缺少有效记录列表")
        for row in part:
            payload(row)
            if "time" in row and not positive(row, "time"):
                raise CheckError(f"第 {page} 页云端条目时间无效")
        rows.extend(part)
        cursor = result.get("next_key")
        if cursor is not None and (isinstance(cursor, bool) or not isinstance(cursor, (str, int))):
            raise CheckError(f"第 {page} 页游标无效")
        more = result.get("has_more")
        if (more is None and "has_more" not in result and cursor in (None, "")) or more in (0, "false", "0"):
            return rows, page
        if more not in (1, "true", "1") or cursor is None or not str(cursor).strip() or str(cursor) in seen:
            raise CheckError(f"第 {page} 页分页状态无效")
        params["next_key"] = str(cursor)
        seen.add(str(cursor))
        await asyncio.sleep(0.2)
    raise CheckError("超过 200 页，本次查询不完整")


def positive(obj, *keys):
    for key in keys:
        try:
            value = float(obj[key])
            if 1 <= value < 100_000_000_000:
                return int(value)
        except (KeyError, TypeError, ValueError, OverflowError):
            continue
    return None


def counts(rows, zone):
    daily = {}
    issues = Counter()
    for row in rows:
        obj = payload(row)
        start = positive(obj, "bedtime", "device_bedtime", "bed_timestamp")
        wake = positive(obj, "wake_up_time", "device_wake_up_time", "out_bed_timestamp") or positive(row, "time")
        if not wake:
            issues["unassigned_wake"] += 1
            continue
        day = datetime.fromtimestamp(wake, zone).date()
        tally = daily.setdefault(day, Counter())
        tally["rows"] += 1
        if not start or wake <= start:
            tally["bad_bounds"] += 1
            continue
        tally["sessions_before_merge"] += 1
        stages = obj.get("items")
        valid = [s for s in stages if isinstance(s, dict) and positive(s, "start_time")
                 and (positive(s, "end_time") or 0) > positive(s, "start_time")] if isinstance(stages, list) else []
        tally["valid_stage_intervals"] += len(valid)
        tally["without_stages"] += int(not valid)
    return daily, issues


async def run(args):
    zone = ZoneInfo(ZONES[args.region])
    today = datetime.now(zone).date()
    if args.date > today:
        raise CheckError("起床日不能晚于今天")
    short = args.date - timedelta(days=1), min(args.date + timedelta(days=2), today + timedelta(days=1))
    windows = [("单晚", *short)]
    if args.month:
        first = args.date.replace(day=1)
        last = min(args.date.replace(day=calendar.monthrange(first.year, first.month)[1]), today)
        windows.append(("月度", first - timedelta(days=1), min(last + timedelta(days=2), today + timedelta(days=1))))
    print(f"仅查询睡眠 · {args.region} · {zone} · 起床日 {args.date}", flush=True)
    for name, first, after in windows:
        print(f"{name}查询范围 {first} 至 {after - timedelta(days=1)}（含）", flush=True)
    cache = ServiceCache(args.region)
    saved = None if args.fresh_login else cache.load()
    adapter = MiFitnessCloudAdapter(region=args.region)
    async with httpx.AsyncClient(timeout=30, follow_redirects=False) as adapter._client:
        if saved:
            adapter._ssecurity, adapter._cookies = saved
            print("正在复用本机运动健康服务会话。", flush=True)
            try:
                first_batch = await read_sleep(adapter, *short, zone)
            except ExpiredService:
                print("已保存的服务会话过期，需要重新授权。", flush=True)
                saved = None
        if not saved:
            secret, location = await sign_in()
            async with httpx.AsyncClient(timeout=30, follow_redirects=False) as callback:
                cookies = await service_login(callback, location)
            adapter._ssecurity, adapter._cookies = secret, cookies
            cache.save(secret, cookies)
            first_batch = await read_sleep(adapter, *short, zone)
        batches = []
        for index, (name, first, after) in enumerate(windows):
            rows, pages = first_batch if index == 0 else await read_sleep(adapter, first, after, zone)
            batches.append(rows)
            daily, issues = counts(rows, zone)
            print(f"{name} 已到末页 {pages} 页，原始 {len(rows)} 行，无法归日起床 {issues['unassigned_wake']}", flush=True)
            days = [args.date] if name == "单晚" else [args.date.replace(day=n) for n in range(1, last.day + 1)]
            for day in days:
                print(day, dict(daily.get(day, {})) or {"rows": 0}, flush=True)
            if args.replay:
                proc = await asyncio.create_subprocess_exec(str(args.replay.resolve()), "--region", args.region,
                    "--date", args.date.isoformat(), stdin=asyncio.subprocess.PIPE)
                await proc.communicate(json.dumps(rows).encode())
                if proc.returncode:
                    raise CheckError("本机 Swift 回放未完成")
        if len(batches) == 2:
            def target_rows(rows):
                selected = []
                for row in rows:
                    obj = payload(row)
                    wake = positive(obj, "wake_up_time", "device_wake_up_time", "out_bed_timestamp") or positive(row, "time")
                    if wake and datetime.fromtimestamp(wake, zone).date() == args.date:
                        selected.append(json.dumps({**row, "value": obj}, sort_keys=True))
                return Counter(selected)
            narrow, wide = map(target_rows, batches)
            print("按目标起床日逐行比较：仅短窗口", (narrow - wide).total(), "仅长窗口", (wide - narrow).total())


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--date", type=date.fromisoformat, required=True)
    cli.add_argument("--region", choices=ZONES, default="cn")
    cli.add_argument("--month", action="store_true")
    cli.add_argument("--fresh-login", action="store_true", help="Use the official login window to switch accounts")
    built = Path(__file__).resolve().parents[2] / "build" / "pc" / "SleepReplay.exe"
    cli.add_argument("--replay", type=Path, default=built if built.is_file() else None,
                     help="Local Swift sleep replay executable (auto-detects build/pc/SleepReplay.exe)")
    try:
        asyncio.run(run(cli.parse_args()))
    except (KeyboardInterrupt, asyncio.CancelledError):
        sys.exit("已取消")
    except CheckError as error:
        sys.exit(str(error))
    except Exception as error:
        # URLs and response bodies can contain private authentication material.
        sys.exit(f"检查未完成（{type(error).__name__}）")
