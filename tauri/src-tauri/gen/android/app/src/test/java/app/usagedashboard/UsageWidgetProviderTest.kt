package app.usagedashboard

import app.usagedashboard.UsageWidgetProvider.Companion.apiSummary
import app.usagedashboard.UsageWidgetProvider.Companion.countdown
import app.usagedashboard.UsageWidgetProvider.Companion.isUnstartedFiveHour
import app.usagedashboard.UsageWidgetProvider.Companion.openRouterSummary
import app.usagedashboard.UsageWidgetProvider.Companion.serviceNote
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class UsageWidgetProviderTest {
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
