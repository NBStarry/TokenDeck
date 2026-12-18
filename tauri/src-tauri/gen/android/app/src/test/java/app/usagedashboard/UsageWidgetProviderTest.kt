package app.usagedashboard

import app.usagedashboard.UsageWidgetProvider.Companion.apiSummary
import app.usagedashboard.UsageWidgetProvider.Companion.countdown
import app.usagedashboard.UsageWidgetProvider.Companion.isUnstartedFiveHour
import app.usagedashboard.UsageWidgetProvider.Companion.markFailedServices
import app.usagedashboard.UsageWidgetProvider.Companion.openRouterSummary
import app.usagedashboard.UsageWidgetProvider.Companion.relayCredentials
import app.usagedashboard.UsageWidgetProvider.Companion.saveRelaySnapshot
import app.usagedashboard.UsageWidgetProvider.Companion.serviceNote
import app.usagedashboard.UsageWidgetProvider.Companion.shouldAutoRefresh
import app.usagedashboard.UsageWidgetProvider.Companion.widgetSnapshot
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class UsageWidgetProviderTest {
    @get:Rule val temp = TemporaryFolder()

    private fun macRelay() = JSONObject(File("../../../tests/fixtures/mac-relay.json").readText())

    private fun JSONObject.service(id: String): JSONObject {
        val services = getJSONArray("services")
        return (0 until services.length()).map { services.getJSONObject(it) }.single { it.getString("id") == id }
    }

    @Test
    fun macRelayConvertsWindowsCreditsApiInfoCurrentAccountAndRouting() {
        val payload = macRelay()
        val doc = widgetSnapshot(payload)
        assertEquals(1_893_456_000_000L, doc.getLong("updatedAtMs"))
        assertEquals(payload.getJSONArray("services").length(), doc.getJSONArray("services").length())
        val codex = doc.service("codex-synthetic-a")
        assertTrue(codex.getBoolean("isCurrentAccount"))
        assertEquals("余 12,346 credits · 重置 2 次", serviceNote(codex))
        val week = codex.getJSONArray("windows").getJSONObject(0)
        assertEquals("周", week.getString("label"))
        assertEquals(42, week.getInt("pct"))
        assertEquals(1_893_801_600_000L, week.getLong("resetAtMs"))
        assertEquals("刷新失败 · 显示上次数据", serviceNote(doc.service("codex-synthetic-b")))
        assertEquals("剩余 \$37.50", apiSummary(doc.service("openrouter").getJSONObject("apiInfo"))?.first)
        assertEquals("Kimi-K3", doc.service("yicloud").getJSONObject("apiInfo").getJSONArray("models").getString(0))
        assertEquals("model-a", doc.service("yichuan").getJSONObject("apiInfo").getJSONArray("models").getString(0))
        val quotas = doc.service("phanthy-code").getJSONObject("apiInfo").getJSONArray("quotas")
        assertEquals("cloud_desktop", quotas.getJSONObject(0).getString("id"))
        assertEquals(874.5, quotas.getJSONObject(0).getDouble("remaining"), 0.0)
        val routing = doc.getJSONObject("routing")
        assertEquals("THROTTLED", routing.getJSONObject("tiers").getString("codex"))
        assertTrue(routing.getString("headline").isNotBlank())
    }

    @Test
    fun failurePreservesOkUsageAndTimestampAndAddsMissingServiceFallbacks() {
        val doc = widgetSnapshot(macRelay())
        val before = doc.getLong("updatedAtMs")
        markFailedServices(doc, listOf("codex-synthetic-a"), "failed")
        val current = doc.service("codex-synthetic-a")
        assertEquals(before, doc.getLong("updatedAtMs"))
        assertTrue(current.getBoolean("stale"))
        assertEquals("ok", current.getString("kind"))
        assertEquals(42, current.getJSONArray("windows").getJSONObject(0).getInt("pct"))
        val empty = JSONObject()
        val fallbacks = mapOf("phanthy-code" to ("Phanthy Code" to "#7C5CFC"),
            "yicloud" to ("易云 TokenFactory" to "#8B5CF6"), "yichuan" to ("Yichuan" to "#0EA5E9"))
        markFailedServices(empty, fallbacks.keys.toList(), "failed")
        assertFalse(empty.has("updatedAtMs"))
        for ((id, expected) in fallbacks) {
            val failed = empty.service(id)
            assertEquals("error", failed.getString("kind"))
            assertEquals(expected, failed.getString("title") to failed.getString("accent"))
        }
    }

    @Test
    fun cacheUsesRawRelayForRustAndCompactWidgetAndRejectsEmptyRefresh() {
        val dir = temp.newFolder()
        val payload = macRelay()
        saveRelaySnapshot(dir, payload, null)
        val cache = File(dir, "usage-dashboard/relay-payload.json")
        val widget = File(dir, "widget.json")
        val original = cache.readText()
        val snapshot = widget.readText()
        assertTrue(payload.similar(JSONObject(original)))
        assertTrue(widgetSnapshot(payload).similar(JSONObject(snapshot)))
        assertThrows(IllegalStateException::class.java) {
            saveRelaySnapshot(dir, JSONObject().put("services", JSONArray()), JSONObject(snapshot))
        }
        assertEquals(original, cache.readText())
        assertEquals(snapshot, widget.readText())
        payload.put("ts", "2030-01-01T01:00:00Z")
        saveRelaySnapshot(dir, payload, JSONObject(snapshot))
        assertTrue(payload.similar(JSONObject(cache.readText())))
        assertEquals(1_893_459_600_000L, JSONObject(widget.readText()).getLong("updatedAtMs"))
        assertEquals(2, dir.walk().count { it.isFile })
    }

    @Test
    fun periodicRefreshRequiresStrictlyOlderThanFifteenMinutesAndNoRecentAttempt() {
        val now = 1_800_000_000_000L
        assertTrue(shouldAutoRefresh(0L, now, 0L))
        assertFalse(shouldAutoRefresh(now + 1L, now, 0L))
        assertFalse(shouldAutoRefresh(now - 900_000L, now, 0L))
        assertTrue(shouldAutoRefresh(now - 900_001L, now, 0L))
        assertFalse(shouldAutoRefresh(0L, now, now - 1L))
        assertTrue(shouldAutoRefresh(0L, now, now - 900_001L))
    }

    @Test
    fun onlyEnabledConfiguredRelayAllowsHttpsOrLocalHttpWithoutDns() {
        val relay = JSONObject().put("url", "https://example.org/").put("secret", "test")
        assertNull(relayCredentials(null))
        assertNull(relayCredentials(relay.put("enabled", false)))
        assertEquals("https://example.org" to "test", relayCredentials(relay.put("enabled", true)))
        assertNull(relayCredentials(relay.put("secret", "  ")))
        relay.put("secret", "test")
        for (host in listOf("localhost", "127.0.0.2", "10.1.2.3", "172.31.0.1", "192.168.1.1", "169.254.1.2",
            "100.64.0.1", "100.127.255.255", "[::1]", "[fd00::1]", "[fe80::2]")) {
            val url = "http://$host:8787"
            assertEquals(url, url to "test", relayCredentials(relay.put("url", url)))
        }
        for (url in listOf("", "http://example.org", "http://8.8.8.8", "http://192.168.1.1.example.org",
            "http://100.63.255.255", "http://100.128.0.1", "http://[2001:db8::1]", "https://user@example.org",
            "http://localhost?secret=x", "file:///tmp", "http://127.0.0.1/path")) {
            assertNull(url, relayCredentials(relay.put("url", url)))
        }
    }

    @Test
    fun creditsRoundToGroupedIntegersExceptBelowOne() {
        for ((balance, expected) in listOf(
            45763.90740175 to "45,764",
            3_001_234_566.5 to "3,001,234,567",
            1.0 to "1",
            0.999 to "1.00",
            0.5 to "0.50",
            0.001 to "0.00",
            0.0 to "0"
        )) {
            assertEquals("balance=$balance", "余 $expected credits", serviceNote(false, false, balance, 0))
        }
    }

    @Test
    fun missingOrInvalidCreditsLeaveOnlyPositiveResets() {
        for (balance in listOf(null, -0.01, Double.NaN, Double.NEGATIVE_INFINITY, Double.POSITIVE_INFINITY)) {
            assertEquals("balance=$balance", "", serviceNote(false, false, balance, 0))
            assertEquals("balance=$balance", "重置 1 次", serviceNote(false, false, balance, 1))
        }
        assertEquals("", serviceNote(false, false, null, -1))
    }

    @Test
    fun resetsAppendToCreditsAndUnlimitedOverridesBalance() {
        assertEquals("余 45,764 credits · 重置 1 次", serviceNote(false, false, 45763.90740175, 1))
        assertEquals("不限额", serviceNote(false, true, null, 0))
        assertEquals("不限额 · 重置 2 次", serviceNote(false, true, 100.0, 2))
    }

    @Test
    fun staleWarningReplacesCreditsAndResets() {
        assertEquals("刷新失败 · 显示上次数据", serviceNote(true, true, 100.0, 1))
        assertEquals("刷新失败 · 显示上次数据", serviceNote(true, false, 0.5, 1))
    }

    @Test
    fun countdownUsesWholeMinutesHoursAndDays() {
        val now = 1_800_000_000_000L
        val minute = 60_000L
        assertEquals("", countdown(0L, now))
        assertEquals("", countdown(now - 1, now))
        assertEquals("", countdown(now, now))
        assertEquals("59m", countdown(now + 60 * minute - 1, now))
        assertEquals("1h0m", countdown(now + 60 * minute, now))
        assertEquals("23h59m", countdown(now + 1_439 * minute, now))
        assertEquals("1d0h", countdown(now + 1_440 * minute, now))
        assertEquals("1d2h", countdown(now + 1_565 * minute, now))
    }

    @Test
    fun onlyFiveHourAliasesWithoutUsageOrResetAreUnstarted() {
        for (label in listOf("5 小时", "5小时", "5时", "5h", " 5H ")) {
            assertTrue(label, isUnstartedFiveHour(label, 0.0, 0L))
        }
        assertFalse(isUnstartedFiveHour("5h", 0.01, 0L))
        assertFalse(isUnstartedFiveHour("5h", 0.0, 1_800_000_000_000L))
        assertFalse(isUnstartedFiveHour("周", 0.0, 0L))
    }

    @Test
    fun apiSummaryHandlesMissingInfoAndOpenRouterLimits() {
        assertNull(apiSummary(null))
        assertEquals("剩余 \$7.50" to "已用 \$2.50 / 限额 \$10.00", openRouterSummary(2.5, 7.5, 10.0))
        assertEquals("剩余 \$0.00" to "已用 \$2.50", openRouterSummary(2.5, 0.0, null))
        assertEquals("已用 \$2.50" to "OpenRouter · 无上限", openRouterSummary(2.5, null, null))
    }
}
