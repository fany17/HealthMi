"""Local Windows sleep-only check. Requires playwright, httpx, pydantic and Edge.
Run with --date YYYY-MM-DD. Add --month to compare the full calendar month.
"""
import argparse
import asyncio
import base64
import calendar
import json
import sys
import time as clock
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
                            grant, verification, notice = grant_status(
                                response.status_code, response.text, response.headers.get("extension-pragma", ""))
                        if grant:
                            async with httpx.AsyncClient(timeout=30, follow_redirects=False) as callback:
                                session = await service_login(callback, *grant)
                            print("已取得运动健康服务会话，开始只读查询。", flush=True)
                            return session
                    except CheckError as exc:
                        notice = str(exc)
                    except (BrowserError, httpx.RequestError):
                        if page.is_closed():
                            break
                        notice = "运动健康登录请求未完成"
                    if attempt == 4 and not verification:
                        raise CheckError(f"{notice}。已停止，尚未请求睡眠接口。")
                    if notice != last_notice:
                        print(notice + "。如小米页面提示验证，请在该页面完成。", flush=True)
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


def service_key(encoded):
    try:
        return base64.b64decode(encoded, validate=True) if isinstance(encoded, str) else b""
    except ValueError:
        return b""


def header_key(pragma):
    if not pragma:
        return b""
    try:
        fields = json.loads(pragma)
    except (TypeError, ValueError):
        return b""
    return service_key(fields.get("ssecurity")) if isinstance(fields, dict) else b""


async def qr_sign_in():
    """Use Xiaomi's own Mi Fitness QR consent flow. Only the health session is retained."""
    callback = "https://sts-hlth.io.mi.com/healthapp/sts"
    params = {"sid": "miothealth", "qs": "%3Fsid%3Dmiothealth%26_json%3Dtrue",
              "callback": callback, "_locale": "zh_CN", "_qrsize": "480", "_hasLogo": "true"}
    async with httpx.AsyncClient(timeout=20, follow_redirects=False) as client, async_playwright() as pw:
        browser = await pw.chromium.launch(channel="msedge", headless=False)
        try:
            page = await browser.new_page()
            while not page.is_closed():
                params["_dc"] = str(int(clock.time() * 1000))
                response = await client.get("https://account.xiaomi.com/longPolling/loginUrl", params=params)
                if response.status_code != 200:
                    raise CheckError(f"小米扫码授权启动失败（HTTP {response.status_code}）")
                fields = json.loads(response.text.removeprefix("&&&START&&&"))
                qr, poll, ttl = fields.get("qr"), fields.get("lp"), fields.get("timeout")
                if (fields.get("code") != 0 or not isinstance(ttl, int) or not 1 <= ttl <= 900
                        or not all(isinstance(url, str) and trusted(url) for url in (qr, poll))
                        or urlsplit(qr).hostname != "account.xiaomi.com"
                        or not urlsplit(poll).hostname.endswith(".account.xiaomi.com")):
                    raise CheckError("小米没有提供有效的运动健康扫码授权")
                img = await client.get(qr)
                if img.status_code != 200 or not img.content.startswith(b"\x89PNG\r\n\x1a\n"):
                    raise CheckError("小米二维码图片未能加载")
                image = base64.b64encode(img.content).decode("ascii")
                await page.set_content('<html lang="zh-CN"><meta charset="utf-8"><title>HealthMi · 小米扫码确认</title>'
                    '<main style="text-align:center;font:20px system-ui"><h2>小米运动健康 · 只读睡眠核对</h2>'
                    '<p>用已登录的小米扫码功能扫描，并在手机上确认。</p>'
                    f'<img width="350" alt="小米账号官方授权二维码" src="data:image/png;base64,{image}">'
                    '<p>二维码由小米账号服务提供，过期会自动更新。</p></main></html>')
                await page.bring_to_front()
                print(f"小米官方二维码已就绪（有效 {ttl} 秒），等待手机确认。", flush=True)
                # A closed window cancels even if the provider is still holding the long poll.
                polling = asyncio.create_task(client.get(poll, timeout=ttl + 10))
                try:
                    deadline = asyncio.get_running_loop().time() + ttl + 5
                    while not polling.done() and not page.is_closed() and asyncio.get_running_loop().time() < deadline:
                        await asyncio.wait({polling}, timeout=1)
                    if page.is_closed():
                        raise CheckError("扫码窗口已关闭，未请求睡眠接口")
                    if not polling.done():
                        continue
                    try:
                        result = polling.result()
                    except httpx.ReadTimeout:
                        continue
                finally:
                    polling.cancel()
                    await asyncio.gather(polling, return_exceptions=True)
                if result.status_code in (408, 504):
                    continue
                grant, _, notice = grant_status(result.status_code, result.text, result.headers.get("extension-pragma", ""))
                if not grant:
                    raise CheckError(notice + "，未请求睡眠接口")
                # Keep the account confirmation cookies out of the service callback.
                async with httpx.AsyncClient(timeout=30, follow_redirects=False) as service:
                    session = await service_login(service, *grant)
                print("小米已确认运动健康授权，开始请求睡眠接口。", flush=True)
                return session
            raise CheckError("扫码窗口已关闭，未请求睡眠接口")
        finally:
            await browser.close()


def grant_status(status, body, pragma=""):
    """Return a scoped grant or a local status. Never log account fields or URLs."""
    prefix = "&&&START&&&"
    body = body.strip()
    if status != 200:
        return None, None, f"运动健康登录 HTTP {status}"
    try:
        data = json.loads(body.removeprefix(prefix))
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
    if isinstance(location, str) and location.partition("?")[0] == "http://sts-hlth.io.mi.com/healthapp/sts":
        location = "https://" + location[len("http://"):]
    secret = service_key(encoded) or header_key(pragma)
    if verification:
        return None, verification, "小米要求在官方页面完成验证"
    if isinstance(location, str) and trusted(location):
        # Some verified logins deliver the key on the service callback itself.
        # A callback alone is not a session. service_login requires both parts.
        if secret or (str(code) == "0" and urlsplit(location).hostname == "sts-hlth.io.mi.com"):
            return (secret, location), None, ""
    return None, verification, ("运动健康授权未就绪（密钥" + ("已返回" if encoded else "缺失")
                                + "，回调" + ("有效" if isinstance(location, str) and trusted(location) else "缺失或无效") + "）")


async def service_login(client, secret, location):
    for _ in range(6):
        if not trusted(location):
            raise CheckError("服务登录目的地址无效")
        response = await client.get(location, follow_redirects=False)
        if urlsplit(location).hostname in {"account.xiaomi.com", "sts-hlth.io.mi.com"}:
            secret = header_key(response.headers.get("extension-pragma", "")) or secret
        if response.is_redirect and response.headers.get("location"):
            location = urljoin(location, response.headers["location"])
            continue
        if not response.is_success:
            raise CheckError(f"服务登录 HTTP {response.status_code}")
        cookies = {c.name: c.value for c in client.cookies.jar if c.name in COOKIE_NAMES and c.value}
        if not ({"serviceToken", "miothealth_serviceToken"} & cookies.keys()):
            raise CheckError("小米未发放运动健康服务会话")
        if not secret:
            raise CheckError("运动健康回调已返回服务 Cookie，但授权正文与回调响应头均未提供有效签名密钥")
        return secret, "; ".join(f"{k}={v}" for k, v in cookies.items())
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
            secret, cookies = await (qr_sign_in() if args.qr_login else sign_in())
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
    cli.add_argument("--qr-login", action="store_true", help="Authorize Mi Fitness once with Xiaomi's official QR code")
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
