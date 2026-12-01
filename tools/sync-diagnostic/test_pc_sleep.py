import json
import unittest
from contextlib import redirect_stdout
from datetime import date
from io import StringIO
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock, Mock, patch

import httpx
import pc_sleep as pc


class SleepLoginTests(unittest.IsolatedAsyncioTestCase):
    args = SimpleNamespace(date=date(2025, 11, 12), region="cn", month=True, fresh_login=False, qr_login=False, replay=None)
    session = (b"fixture", "serviceToken=fixture")
    callback = "https://sts-hlth.io.mi.com/healthapp/sts"

    def setUp(self):
        self.cache = self.enterContext(patch.object(pc, "ServiceCache")).return_value
        self.cache.load.return_value = self.session
        self.login = self.enterContext(patch.object(pc, "sign_in", new_callable=AsyncMock))
        self.login.return_value = self.session
        self.fetch = self.enterContext(patch.object(pc, "read_sleep", new_callable=AsyncMock))
        self.fetch.return_value = ([], 1)
        self.enterContext(redirect_stdout(StringIO()))

    async def test_cached_session_runs_each_window_once(self):
        await pc.run(self.args)
        self.login.assert_not_awaited()
        self.assertEqual(self.fetch.await_count, 2)
        self.assertNotEqual(self.fetch.await_args_list[0].args[1:3], self.fetch.await_args_list[1].args[1:3])

    async def test_expired_session_renews_once(self):
        self.fetch.side_effect = [pc.ExpiredService(), ([], 1), ([], 2)]
        await pc.run(self.args)
        self.login.assert_awaited_once()
        self.cache.save.assert_called_once_with(*self.session)

    async def test_network_or_paging_error_preserves_cache(self):
        self.fetch.side_effect = pc.CheckError()
        with self.assertRaises(pc.CheckError):
            await pc.run(self.args)
        self.login.assert_not_awaited()
        self.cache.save.assert_not_called()

    async def test_new_service_session_survives_interrupted_first_query(self):
        self.cache.load.return_value = None
        self.fetch.side_effect = pc.CheckError()
        with self.assertRaises(pc.CheckError):
            await pc.run(self.args)
        self.cache.save.assert_called_once_with(*self.session)

    async def test_incomplete_service_callback_never_cached(self):
        self.cache.load.return_value = None
        self.login.side_effect = pc.CheckError()
        with self.assertRaises(pc.CheckError):
            await pc.run(self.args)
        self.cache.save.assert_not_called()
        self.fetch.assert_not_awaited()

    async def test_explicit_account_change_skips_cache(self):
        await pc.run(SimpleNamespace(**{**vars(self.args), "fresh_login": True}))
        self.cache.load.assert_not_called()
        self.login.assert_awaited_once()


class GrantTests(unittest.TestCase):
    def test_grants_and_pending_statuses(self):
        callback = "https://sts-hlth.io.mi.com/healthapp/sts"
        verify = "https://account.xiaomi.com/verify"
        def grant(**fields):
            return pc.grant_status(200, "&&&START&&&" + json.dumps(fields))
        self.assertEqual(grant(code=0, ssecurity="dGVzdA==", location=callback)[0], (b"test", callback))
        self.assertEqual(grant(code=70016, notificationUrl=verify)[:2], (None, verify))
        for value in ("https://xiaomi.com.invalid/verify", "http://account.xiaomi.com/", "https://user@mi.com/"):
            self.assertEqual(grant(notificationUrl=value)[:2], (None, None))
        for fields in ({"location": callback}, {"ssecurity": "?"}, {"code": "private-error"}):
            result, _, notice = grant(**fields)
            self.assertIsNone(result)
            self.assertNotIn(callback, notice)
            self.assertNotIn("private-error", notice)
        self.assertIsNone(pc.grant_status(503, "")[0])
        self.assertEqual(pc.grant_status(200, json.dumps(dict(code=0, location=callback)),
                         '{"ssecurity":"dGVzdA=="}')[0], (b"test", callback))
        self.assertEqual(grant(code=0, location=callback.replace("https:", "http:"))[0], (b"", callback))

    def test_windows_cache_uses_only_service_session(self):
        cache = pc.ServiceCache("cn")
        cache.vault = Mock()
        secret, cookies = b"test", "serviceToken=fixture"
        with redirect_stdout(StringIO()):
            cache.save(secret, cookies)
        service, account, value = cache.vault.set_password.call_args.args
        self.assertEqual((service, account), ("HealthMi.PC.Sleep.cn", "service-session"))
        cache.vault.get_password.return_value = value
        self.assertEqual(cache.load(), (secret, cookies))


class SleepResponseTests(unittest.IsolatedAsyncioTestCase):
    async def test_qr_consent_checks_the_service_before_returning(self):
        qr = "https://account.xiaomi.com/qr/fixture"
        poll = "https://ak.lp.account.xiaomi.com/fixture"
        callback = "https://sts-hlth.io.mi.com/healthapp/sts"
        def transport(request):
            if request.url.path == "/longPolling/loginUrl":
                self.assertEqual(request.url.params["sid"], "miothealth")
                return httpx.Response(200, json=dict(code=0, qr=qr, lp=poll, timeout=300))
            if str(request.url) == qr:
                return httpx.Response(200, content=b"\x89PNG\r\n\x1a\nfixture")
            if str(request.url) == poll:
                return httpx.Response(200, json=dict(code=0, location=callback),
                                      headers={"set-cookie": "passToken=private; Domain=.xiaomi.com; Secure"})
            self.assertEqual(str(request.url), callback)
            self.assertNotIn("passToken", request.headers.get("cookie", ""))
            return httpx.Response(200, headers={"extension-pragma": '{"ssecurity":"dGVzdA=="}',
                                                "set-cookie": "serviceToken=fixture; Secure; Path=/"})
        client = httpx.AsyncClient
        def exchange(**kwargs):
            return client(transport=httpx.MockTransport(transport), **kwargs)
        page, browser = AsyncMock(), AsyncMock()
        page.is_closed = Mock(return_value=False)
        browser.new_page.return_value = page
        driver = MagicMock()
        driver.__aenter__.return_value = SimpleNamespace(chromium=SimpleNamespace(launch=AsyncMock(return_value=browser)))
        with patch.object(pc, "async_playwright", return_value=driver), \
                patch.object(pc.httpx, "AsyncClient", exchange), redirect_stdout(StringIO()):
            self.assertEqual(await pc.qr_sign_in(), (b"test", "serviceToken=fixture"))
        self.assertNotIn(poll, page.set_content.await_args.args[0])
        browser.close.assert_awaited_once()

    async def test_verification_and_grant_share_one_browser(self):
        callback = "https://sts-hlth.io.mi.com/healthapp/sts"
        verification = "https://account.xiaomi.com/verify"
        responses = iter([{"code": 70016, "notificationUrl": verification},
                          {"code": 0, "ssecurity": "dGVzdA==", "location": callback}])
        def transport(request):
            if str(request.url) == callback:
                self.assertNotIn("passToken", request.headers.get("cookie", ""))
                return httpx.Response(200, headers={"set-cookie": "serviceToken=fixture; Path=/; Secure"})
            self.assertEqual(request.url.host, "account.xiaomi.com")
            self.assertEqual(request.url.params["sid"], "miothealth")
            self.assertEqual(set(part.split("=")[0].strip() for part in request.headers["cookie"].split(";")),
                             {"userId", "passToken"})
            return httpx.Response(200, text="&&&START&&&" + json.dumps(next(responses)))
        client = httpx.AsyncClient
        def exchange(**kwargs):
            return client(transport=httpx.MockTransport(transport), **kwargs)
        browser, context, page = AsyncMock(), AsyncMock(), Mock()
        browser.new_context.return_value = context
        context.new_page.return_value = page
        context.cookies.return_value = [
            dict(name=name, value="fixture", domain="account.xiaomi.com")
            for name in ("userId", "passToken", "irrelevant")
        ]
        page.is_closed.return_value = False
        def load(*args, **kwargs):
            page.on.call_args.args[1]()
        page.goto = AsyncMock(side_effect=load)
        chromium = SimpleNamespace(launch=AsyncMock(return_value=browser))
        driver = MagicMock()
        driver.__aenter__.return_value = SimpleNamespace(chromium=chromium)
        with patch.object(pc, "async_playwright", return_value=driver), \
                patch.object(pc.httpx, "AsyncClient", exchange), redirect_stdout(StringIO()):
            self.assertEqual(await pc.sign_in(), (b"test", "serviceToken=fixture"))
        chromium.launch.assert_awaited_once()
        self.assertEqual([call.args[0] for call in page.goto.await_args_list], [pc.LOGIN, verification])
        browser.close.assert_awaited_once()

    async def test_only_explicit_auth_failures_require_new_session(self):
        window = (date(2025, 11, 11), date(2025, 11, 14), pc.ZoneInfo("Asia/Shanghai"))
        for status, error in ((401, pc.ExpiredService), (403, pc.ExpiredService), (503, pc.CheckError)):
            request = httpx.Request("POST", "https://hlth.io.mi.com/")
            response = httpx.Response(status, request=request)
            try:
                response.raise_for_status()
            except httpx.HTTPStatusError as cause:
                wrapped = RuntimeError("fixture")
                wrapped.__cause__ = cause
            adapter = SimpleNamespace(region="cn", _request=AsyncMock(side_effect=wrapped))
            with self.assertRaises(pc.CheckError) as caught:
                await pc.read_sleep(adapter, *window)
            self.assertIs(type(caught.exception), error)


if __name__ == "__main__":
    unittest.main()
