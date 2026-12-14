package app.usagedashboard

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Color
import android.os.Build
import android.util.TypedValue
import android.view.View
import android.widget.RemoteViews
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.GregorianCalendar
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.atomic.AtomicBoolean

// 单服务主屏小组件:每个实例绑定一个渠道(WidgetConfigActivity 选定,存 SharedPreferences),
// 读 Rust 写的 dataDir/widget.json,按该渠道渲染窗口进度条 / 余额。点击触发单次批量刷新。
class UsageWidgetProvider : AppWidgetProvider() {
    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        when (intent.action) {
            ACTION_RENDER -> refreshAll(context)
            ACTION_REFRESH -> {
                val id = intent.getIntExtra(
                    AppWidgetManager.EXTRA_APPWIDGET_ID,
                    AppWidgetManager.INVALID_APPWIDGET_ID
                )
                val requestedIds = if (id == AppWidgetManager.INVALID_APPWIDGET_ID) {
                    collectAllWidgetServiceIds(context)
                } else {
                    listOfNotNull(
                        context.getSharedPreferences("usage_widget", Context.MODE_PRIVATE)
                            .getString("svc_$id", null)
                    )
                }
                val pending = goAsync()
                Thread {
                    try {
                        refreshAllWidgetsInBackground(context, requestedIds)
                    } finally {
                        pending.finish()
                    }
                }.start()
            }
        }
    }

    override fun onUpdate(context: Context, mgr: AppWidgetManager, ids: IntArray) {
        for (id in ids) renderOne(context, mgr, id)
    }

    override fun onDeleted(context: Context, ids: IntArray) {
        val p = context.getSharedPreferences("usage_widget", Context.MODE_PRIVATE).edit()
        for (id in ids) {
            p.remove("svc_$id")
            p.remove("style_$id")
        }
        p.apply()
    }

    companion object {
        private const val ACTION_REFRESH = "app.usagedashboard.WIDGET_REFRESH"
        const val ACTION_RENDER = "app.usagedashboard.WIDGET_RENDER"

        // 收紧超时至 4s + 4s = 8s 上限,严格低于 Android BroadcastReceiver goAsync() 10s ANR 阈值。
        private const val CONNECT_TIMEOUT_MS = 4_000
        private const val READ_TIMEOUT_MS = 4_000
        private const val MAX_RESPONSE_BYTES = 4 * 1024 * 1024

        private val WIDGET_FILE_LOCK = Any()
        private val REFRESH_IN_FLIGHT = AtomicBoolean(false)
        private val ISO8601_REGEX = Regex(
            """^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:?\d{2})$"""
        )

        // App 离开前台时刷新所有实例。
        fun refreshAll(context: Context) {
            val mgr = AppWidgetManager.getInstance(context)
            val cn = ComponentName(context, UsageWidgetProvider::class.java)
            for (id in mgr.getAppWidgetIds(cn)) renderOne(context, mgr, id)
        }

        fun barColor(pct: Int): Int = when {
            pct >= 90 -> Color.parseColor("#F85149")
            pct >= 75 -> Color.parseColor("#D29922")
            else -> Color.parseColor("#3FB950")
        }

        private val WIN_ROW = intArrayOf(R.id.w_win0, R.id.w_win1, R.id.w_win2)
        private val WIN_LABEL = intArrayOf(R.id.w_win0_label, R.id.w_win1_label, R.id.w_win2_label)
        private val WIN_RESET = intArrayOf(R.id.w_win0_reset, R.id.w_win1_reset, R.id.w_win2_reset)
        private val WIN_PCT = intArrayOf(R.id.w_win0_pct, R.id.w_win1_pct, R.id.w_win2_pct)
        private val WIN_BAR = intArrayOf(R.id.w_win0_bar, R.id.w_win1_bar, R.id.w_win2_bar)

        private data class WidgetStyle(
            val dot: Float,
            val title: Float,
            val updated: Float,
            val label: Float,
            val reset: Float,
            val pct: Float,
            val balance: Float,
            val balanceSub: Float,
            val status: Float,
            val rootHPad: Int,
            val rootTopPad: Int,
            val rootBottomPad: Int,
            val headerBottom: Int,
            val rowGap: Int,
            val refreshSize: Float,
            val refreshPad: Int,
            val barHeight: Float,
        )

        private fun widgetStyle(context: Context, id: Int): WidgetStyle {
            return when (
                context.getSharedPreferences("usage_widget", Context.MODE_PRIVATE)
                    .getString("style_$id", "large")
            ) {
                "compact" -> WidgetStyle(9f, 12f, 8f, 10.5f, 8f, 10.5f, 18f, 10f, 11f, 9, 3, 7, 3, 3, 22f, 4, 4f)
                "standard" -> WidgetStyle(9.5f, 13f, 8.5f, 11f, 8.5f, 11f, 19f, 10.5f, 11.5f, 10, 3, 8, 4, 4, 23f, 4, 4.5f)
                else -> WidgetStyle(10f, 13.5f, 8.5f, 11.5f, 8.5f, 11.5f, 19.5f, 11f, 12f, 11, 3, 9, 4, 4, 24f, 4, 4.5f)
            }
        }

        fun dp(context: Context, v: Int): Int =
            TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), context.resources.displayMetrics).toInt()

        fun setSp(views: RemoteViews, viewId: Int, size: Float) {
            views.setTextViewTextSize(viewId, TypedValue.COMPLEX_UNIT_SP, size)
        }

        private fun applyWidgetStyle(context: Context, views: RemoteViews, style: WidgetStyle) {
            setSp(views, R.id.w_dot, style.dot)
            setSp(views, R.id.w_title, style.title)
            setSp(views, R.id.w_updated, style.updated)
            for (i in 0 until 3) {
                setSp(views, WIN_LABEL[i], style.label)
                setSp(views, WIN_RESET[i], style.reset)
                setSp(views, WIN_PCT[i], style.pct)
            }
            setSp(views, R.id.w_bal_value, style.balance)
            setSp(views, R.id.w_bal_sub, style.balanceSub)
            setSp(views, R.id.w_status, style.status)

            views.setViewPadding(
                R.id.w_root,
                dp(context, style.rootHPad),
                dp(context, style.rootTopPad),
                dp(context, style.rootHPad),
                dp(context, style.rootBottomPad)
            )
            views.setViewPadding(R.id.w_header, 0, 0, 0, dp(context, style.headerBottom))
            views.setViewPadding(R.id.w_win1, 0, dp(context, style.rowGap), 0, 0)
            views.setViewPadding(R.id.w_win2, 0, dp(context, style.rowGap), 0, 0)
            val refreshPad = dp(context, style.refreshPad)
            views.setViewPadding(R.id.w_refresh, refreshPad, refreshPad, refreshPad, refreshPad)
            if (Build.VERSION.SDK_INT >= 31) {
                views.setViewLayoutWidth(R.id.w_refresh, style.refreshSize, TypedValue.COMPLEX_UNIT_DIP)
                views.setViewLayoutHeight(R.id.w_refresh, style.refreshSize, TypedValue.COMPLEX_UNIT_DIP)
                views.setViewLayoutWidth(R.id.w_refresh_hit, style.refreshSize + 10f, TypedValue.COMPLEX_UNIT_DIP)
                views.setViewLayoutHeight(R.id.w_refresh_hit, style.refreshSize + 2f, TypedValue.COMPLEX_UNIT_DIP)
                for (bar in WIN_BAR) {
                    views.setViewLayoutHeight(bar, style.barHeight, TypedValue.COMPLEX_UNIT_DIP)
                }
            }
        }

        fun displayTitle(serviceId: String?, title: String): String =
            if (serviceId == "codex") "Codex" else title

        // 重置倒计时:>=24 小时显示 "XdYh",>=1 小时显示 "XhYm",否则 "Xm";已过/无则空。
        fun countdown(resetMs: Long): String {
            if (resetMs <= 0L) return ""
            val diff = resetMs - System.currentTimeMillis()
            if (diff <= 0L) return ""
            val totalMin = (diff / 60_000L).toInt()
            val totalHours = totalMin / 60
            val m = totalMin % 60
            return when {
                totalHours >= 24 -> {
                    val d = totalHours / 24
                    val h = totalHours % 24
                    "${d}d${h}h"
                }
                totalHours >= 1 -> "${totalHours}h${m}m"
                else -> "${m}m"
            }
        }

        fun isUnstartedFiveHour(label: String, rawPct: Double, resetAtMs: Long): Boolean {
            if (rawPct != 0.0 || resetAtMs > 0L) return false
            val norm = label.trim().lowercase(Locale.US)
            return norm == "5 小时" || norm == "5小时" || norm == "5h" || norm == "5时"
        }

        fun renderOne(context: Context, mgr: AppWidgetManager, id: Int) {
            val views = RemoteViews(context.packageName, R.layout.usage_widget)
            applyWidgetStyle(context, views, widgetStyle(context, id))
            val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            val refresh = Intent(context, UsageWidgetProvider::class.java)
                .setAction(ACTION_REFRESH)
                .putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id)
            val refreshPending = PendingIntent.getBroadcast(context, 100_000 + id, refresh, flags)
            views.setOnClickPendingIntent(R.id.w_refresh, refreshPending)
            views.setOnClickPendingIntent(
                R.id.w_refresh_hit,
                PendingIntent.getBroadcast(context, 110_000 + id, refresh, flags)
            )

            val serviceId = context.getSharedPreferences("usage_widget", Context.MODE_PRIVATE)
                .getString("svc_$id", null)
            val svc = findService(context, serviceId)

            // 点击行为:未选渠道 → 打开配置页选渠道;已配置 → 触发批量刷新。
            if (serviceId == null) {
                val cfg = Intent(context, WidgetConfigActivity::class.java)
                    .putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id)
                    .setAction("cfg_$id")
                views.setOnClickPendingIntent(R.id.w_root, PendingIntent.getActivity(context, id, cfg, flags))
            } else {
                views.setOnClickPendingIntent(R.id.w_root, refreshPending)
            }

            if (svc == null) {
                showStatus(views, if (serviceId == null) "点击选择渠道" else "打开 App 加载数据", "#8E8E93")
                views.setTextViewText(R.id.w_title, "用量")
                views.setTextColor(R.id.w_dot, Color.GRAY)
                views.setTextViewText(R.id.w_updated, "")
                mgr.updateAppWidget(id, views)
                return
            }

            val titlePrefix = if (svc.optBoolean("isCurrentAccount", false)) "当前 · " else ""
            views.setTextViewText(
                R.id.w_title,
                titlePrefix + displayTitle(optionalString(svc, "id"), stringOr(svc, "title", "用量"))
            )
            views.setTextColor(R.id.w_dot, parseColorOrGray(stringOr(svc, "accent", "#8E8E93")))
            views.setTextViewText(R.id.w_updated, updatedText(context))
            views.setTextColor(R.id.w_updated, Color.parseColor("#6E6E73"))

            when (svc.optString("kind", "")) {
                "loading" -> showStatus(views, "加载中…", "#8E8E93")
                "error" -> showStatus(views, stringOr(svc, "message", "出错了"), "#F85149")
                "ok" -> {
                    val balance = svc.optJSONObject("balance")
                    val summary = apiSummary(svc.optJSONObject("apiInfo"))
                    if (summary != null) {
                        views.setViewVisibility(R.id.w_windows, View.GONE)
                        views.setViewVisibility(R.id.w_status, View.GONE)
                        views.setViewVisibility(R.id.w_balance, View.VISIBLE)
                        views.setTextViewText(R.id.w_bal_value, summary.first)
                        views.setTextViewText(R.id.w_bal_sub, summary.second)
                        val quota = svc.optJSONObject("apiInfo")?.optJSONArray("quotas") != null
                        if (quota) {
                            setSp(views, R.id.w_bal_value, 12f)
                            setSp(views, R.id.w_bal_sub, 12f)
                        }
                    } else if (balance != null) {
                        renderBalance(views, balance)
                    } else {
                        renderWindows(views, svc.optJSONArray("windows"))
                    }
                    val note = serviceNote(svc)
                    if (note.isNotEmpty()) {
                        views.setViewVisibility(R.id.w_status, View.VISIBLE)
                        views.setTextViewText(R.id.w_status, note)
                        views.setTextColor(R.id.w_status, Color.parseColor(if (svc.optBoolean("stale")) "#D29922" else "#8E8E93"))
                    }
                }
                else -> showStatus(views, "无数据", "#8E8E93")
            }
            applyServiceHealth(views, svc, R.id.w_dot, R.id.w_updated, R.id.w_status)
            mgr.updateAppWidget(id, views)
        }

        fun applyServiceHealth(views: RemoteViews, svc: JSONObject, dot: Int, updated: Int, status: Int) {
            val color = when {
                svc.optString("kind") == "error" -> Color.parseColor("#F85149")
                svc.optString("kind") == "ok" && svc.optBoolean("stale") -> Color.parseColor("#D29922")
                else -> return
            }
            // The header stays visible even when a small widget clips the cached-data note.
            views.setTextViewText(updated, "⚠ 刷新失败")
            views.setTextColor(updated, color)
            views.setTextColor(dot, color)
            views.setTextColor(status, color)
        }

        fun apiSummary(info: JSONObject?): Pair<String, String>? {
            if (info == null) return null
            val openRouter = info.optJSONObject("openRouter")
            if (openRouter != null) {
                val used = safeDouble(openRouter, "used", 0.0)
                val remaining = optionalFiniteDouble(openRouter, "remaining")
                val limit = optionalFiniteDouble(openRouter, "limit")
                val title = if (remaining != null) {
                    "剩余 $%.2f".format(Locale.US, remaining)
                } else {
                    "已用 $%.2f".format(Locale.US, used)
                }
                val sub = when {
                    remaining != null && limit != null -> "已用 $%.2f / 限额 $%.2f".format(Locale.US, used, limit)
                    remaining != null -> "已用 $%.2f".format(Locale.US, used)
                    else -> "OpenRouter · 无上限"
                }
                return Pair(title, sub)
            }
            val quotas = info.optJSONArray("quotas")
            if (quotas != null && quotas.length() == 2) {
                val format = java.text.NumberFormat.getNumberInstance()
                val rows = (0 until quotas.length()).mapNotNull { index ->
                    val quota = quotas.optJSONObject(index) ?: return@mapNotNull null
                    val name = if (stringOr(quota, "id", "") == "cloud_desktop") "云端" else "非云端"
                    val rem = safeDouble(quota, "remaining", 0.0)
                    val tot = safeDouble(quota, "total", 0.0)
                    "$name ${format.format(rem)} / ${format.format(tot)}"
                }
                if (rows.size == 2) {
                    return Pair(rows[0], rows[1])
                }
            }
            val balances = info.optJSONArray("balances")
            if (balances != null && balances.length() > 0) {
                val b = balances.optJSONObject(0) ?: return null
                val title = "%s %.2f".format(Locale.US, stringOr(b, "currency", ""), safeDouble(b, "total", 0.0))
                val sub = if (balances.length() > 1) {
                    "共 ${balances.length()} 种币种 · App 查看详情"
                } else {
                    "充值 %.2f · 赠金 %.2f".format(
                        Locale.US,
                        safeDouble(b, "toppedUp", 0.0),
                        safeDouble(b, "granted", 0.0)
                    )
                }
                return Pair(title, sub)
            }
            val models = info.optJSONArray("models") ?: return Pair("数据暂不可用", "打开 App 查看")
            return Pair("密钥查询正常", "${models.length()} 个授权模型 · 暂无额度查询")
        }

        fun serviceNote(svc: JSONObject): String {
            val parts = mutableListOf<String>()
            if (svc.optBoolean("stale", false)) return "刷新失败 · 显示上次数据"
            if (svc.has("codexCredits")) {
                val info = svc.optJSONObject("codexCredits")
                val raw = info?.opt("balance")
                val value = (raw as? Number)?.toDouble()?.takeIf { it.isFinite() && it >= 0.0 }
                val text = when {
                    info?.optBoolean("unlimited", false) == true -> "不限额"
                    value != null -> {
                        val format = java.text.NumberFormat.getNumberInstance()
                        format.maximumFractionDigits = 340
                        format.format(value) + " credits"
                    }
                    else -> "暂不可用"
                }
                parts.add("剩余额度 · $text")
            }
            val reset = svc.optJSONObject("resetCredits")
            if (reset != null) {
                parts.add("重置 ${reset.optInt("availableCount", 0)} 次")
                val credits = reset.optJSONArray("credits")
                val dates = (0 until (credits?.length() ?: 0)).mapNotNull { idx ->
                    val item = credits?.optJSONObject(idx) ?: return@mapNotNull null
                    isoMs(optionalString(item, "expiresAt"))
                }
                dates.minOrNull()?.let {
                    parts.add(SimpleDateFormat("MM/dd HH:mm", Locale.getDefault()).format(Date(it)) + " 到期")
                }
            }
            return parts.joinToString(" · ")
        }

        fun findService(context: Context, serviceId: String?): JSONObject? {
            if (serviceId == null) return null
            return try {
                val doc = readWidgetDoc(context) ?: return null
                val arr = doc.optJSONArray("services") ?: return null
                (0 until arr.length()).asSequence()
                    .mapNotNull { arr.optJSONObject(it) }
                    .firstOrNull { optionalString(it, "id") == serviceId }
            } catch (_: Exception) {
                null
            }
        }

        fun updatedText(context: Context): String {
            return try {
                val doc = readWidgetDoc(context) ?: return ""
                val ms = doc.optLong("updatedAtMs", 0L)
                if (ms > 0L) "更新于 " + SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(ms)) else ""
            } catch (_: Exception) {
                ""
            }
        }

        private fun parseColorOrGray(hex: String): Int =
            try { Color.parseColor(hex) } catch (_: Exception) { Color.GRAY }

        private fun showStatus(views: RemoteViews, text: String, color: String) {
            views.setViewVisibility(R.id.w_windows, View.GONE)
            views.setViewVisibility(R.id.w_balance, View.GONE)
            views.setViewVisibility(R.id.w_status, View.VISIBLE)
            views.setTextViewText(R.id.w_status, text)
            views.setTextColor(R.id.w_status, parseColorOrGray(color))
        }

        private fun renderWindows(views: RemoteViews, wins: JSONArray?) {
            views.setViewVisibility(R.id.w_status, View.GONE)
            views.setViewVisibility(R.id.w_balance, View.GONE)
            views.setViewVisibility(R.id.w_windows, View.VISIBLE)
            val n = wins?.length() ?: 0
            if (n == 0) {
                showStatus(views, "无可展示窗口", "#8E8E93")
                return
            }
            var rendered = 0
            for (i in 0 until 3) {
                val w = if (i < n) wins?.optJSONObject(i) else null
                if (w != null) {
                    val label = stringOr(w, "label", "")
                    val rawPct = safeDouble(w, "pct", 0.0)
                    val pct = Math.round(rawPct).toInt().coerceIn(0, 100)
                    val resetAtMs = w.optLong("resetAtMs", 0L)
                    val unstarted = isUnstartedFiveHour(label, rawPct, resetAtMs)
                    views.setViewVisibility(WIN_ROW[i], View.VISIBLE)
                    views.setTextViewText(WIN_LABEL[i], label)
                    views.setTextViewText(WIN_RESET[i], if (unstarted) "" else countdown(resetAtMs))
                    views.setTextViewText(WIN_PCT[i], if (unstarted) "未启" else "$pct%")
                    val tint = if (unstarted) Color.parseColor("#8E8E93") else barColor(pct)
                    views.setTextColor(WIN_PCT[i], tint)
                    views.setProgressBar(WIN_BAR[i], 100, pct, false)
                    if (Build.VERSION.SDK_INT >= 31) {
                        views.setColorStateList(WIN_BAR[i], "setProgressTintList", ColorStateList.valueOf(tint))
                    }
                    rendered++
                } else {
                    views.setViewVisibility(WIN_ROW[i], View.GONE)
                }
            }
            if (rendered == 0) {
                showStatus(views, "无可展示窗口", "#8E8E93")
            }
        }

        private fun renderBalance(views: RemoteViews, b: JSONObject) {
            views.setViewVisibility(R.id.w_status, View.GONE)
            views.setViewVisibility(R.id.w_windows, View.GONE)
            views.setViewVisibility(R.id.w_balance, View.VISIBLE)
            val cur = stringOr(b, "currency", "$")
            val bal = safeDouble(b, "balance", 0.0)
            val used = safeDouble(b, "used", 0.0)
            views.setTextViewText(R.id.w_bal_value, "余额 $cur%.2f".format(Locale.US, bal))
            val req = if (b.has("requestCount") && !b.isNull("requestCount")) b.optLong("requestCount", -1L).takeIf { it >= 0L } else null
            val sub = if (req != null) {
                "消耗 $cur%.2f · %,d 次".format(Locale.US, used, req)
            } else {
                "消耗 $cur%.2f".format(Locale.US, used)
            }
            views.setTextViewText(R.id.w_bal_sub, sub)
        }

        internal fun collectAllWidgetServiceIds(context: Context): List<String> {
            val mgr = AppWidgetManager.getInstance(context)
            val prefs = context.getSharedPreferences("usage_widget", Context.MODE_PRIVATE)
            val ids = LinkedHashSet<String>()
            val singleCn = ComponentName(context, UsageWidgetProvider::class.java)
            for (wid in mgr.getAppWidgetIds(singleCn)) {
                prefs.getString("svc_$wid", null)?.let { ids.add(it) }
            }
            val doubleCn = ComponentName(context, UsageDoubleWidgetProvider::class.java)
            for (wid in mgr.getAppWidgetIds(doubleCn)) {
                prefs.getString("double_top_$wid", null)?.let { ids.add(it) }
                prefs.getString("double_bottom_$wid", null)?.let { ids.add(it) }
            }
            return ids.toList()
        }

        // 单次刷新核心入口:仅发起 1 次 GET /usage 批量更新全部服务并重绘单/双小组件。
        // 失败时仅对既有 "ok" 缓存标 stale=true,不覆写摧毁旧数据,不污染全局 updatedAtMs。
        internal fun refreshAllWidgetsInBackground(context: Context, requestedServiceIds: List<String>) {
            if (!REFRESH_IN_FLIGHT.compareAndSet(false, true)) {
                return
            }
            try {
                try {
                    val fetched = fetchRelayBatch(context)
                    if (fetched != null) {
                        writeWidgetDocAtomic(context, fetched)
                    } else {
                        markFailurePreservingOkCache(context, requestedServiceIds, "请先配置手机中转")
                    }
                } catch (e: Exception) {
                    markFailurePreservingOkCache(context, requestedServiceIds, e.message ?: "刷新失败")
                }
                refreshAll(context)
                UsageDoubleWidgetProvider.refreshAll(context)
            } finally {
                REFRESH_IN_FLIGHT.set(false)
            }
        }

        // 发起单次 GET /usage 批量拉取全部服务与精简 routing,返回完整待落盘的 widget.json 对象。
        // 未启用中转时返回 null;网络/鉴权/格式错误抛异常交由上层保缓存降级处理。
        private fun fetchRelayBatch(context: Context): JSONObject? {
            val config = try {
                readJson(File(context.dataDir, "usage-bar/config.json"))
            } catch (_: Exception) {
                return null
            }
            val relay = config.optJSONObject("relay") ?: return null
            if (!relay.optBoolean("enabled", false)) return null
            val url = stringOr(relay, "url", "").trimEnd('/')
            val secret = stringOr(relay, "secret", "")
            if (url.isEmpty() || secret.isEmpty()) return null

            val (payload, status) = httpGet(
                "$url/usage",
                mapOf("Authorization" to "Bearer $secret", "Accept" to "application/json")
            )
            if (status == 401) throw IllegalStateException("中转密钥无效,请重新扫码")
            if (status in 300..399) throw IllegalStateException("中转地址发生重定向 (HTTP $status)")
            if (status !in 200..299) throw IllegalStateException("中转返回 HTTP $status")

            val rawServices = payload.optJSONArray("services")
                ?: throw IllegalStateException("中转数据格式异常")
            val outServices = JSONArray()
            for (i in 0 until rawServices.length()) {
                val item = rawServices.optJSONObject(i) ?: continue
                val cfg = item.optJSONObject("config") ?: continue
                val serviceId = optionalString(cfg, "id") ?: continue
                val statusObj = item.optJSONObject("status") ?: continue
                try {
                    val converted = relaySnapshotService(context, serviceId, cfg, statusObj)
                        .put("isCurrentAccount", item.optBoolean("isCurrentAccount", false))
                    outServices.put(converted)
                } catch (_: Exception) {
                    // 单条服务异常隔离,不连坐其他服务。
                }
            }
            if (outServices.length() == 0) {
                throw IllegalStateException("中转返回空服务列表")
            }

            val updatedAtMs = isoMs(optionalString(payload, "ts")) ?: System.currentTimeMillis()
            val doc = JSONObject()
                .put("updatedAtMs", updatedAtMs)
                .put("services", outServices)

            compactRouting(payload.optJSONObject("routing"))?.let { doc.put("routing", it) }
            return doc
        }

        private fun compactRouting(raw: JSONObject?): JSONObject? {
            if (raw == null) return null
            val routingObj = raw.optJSONObject("routing") ?: return null
            val poolsObj = raw.optJSONObject("pools") ?: return null
            val headline = stringOr(routingObj, "headline", "")
            val tiers = JSONObject()
                .put("gemini", stringOr(poolsObj.optJSONObject("gemini") ?: JSONObject(), "tier", "UNKNOWN"))
                .put("claude", stringOr(poolsObj.optJSONObject("claude") ?: JSONObject(), "tier", "UNKNOWN"))
                .put("codex", stringOr(poolsObj.optJSONObject("codex") ?: JSONObject(), "tier", "UNKNOWN"))
            return JSONObject()
                .put("headline", headline)
                .put("generatedAt", stringOr(raw, "generatedAt", ""))
                .put("tiers", tiers)
        }

        // 请求失败时:
        // 1) 绝不污染全局 updatedAtMs;
        // 2) 对既有 kind=="ok" 服务仅标记 stale=true,完整保留旧用量/余额/apiInfo;
        // 3) 仅对无有效缓存的请求服务写入 error 占位。
        private fun markFailurePreservingOkCache(
            context: Context,
            requestedServiceIds: List<String>,
            errorMessage: String
        ) {
            val doc = widgetDoc(context)
            val existingServices = doc.optJSONArray("services") ?: JSONArray()
            val out = JSONArray()
            val existingOkIds = HashSet<String>()
            val seenIds = HashSet<String>()

            for (i in 0 until existingServices.length()) {
                val svc = existingServices.optJSONObject(i) ?: continue
                val sid = optionalString(svc, "id") ?: continue
                seenIds.add(sid)
                if (svc.optString("kind", "") == "ok") {
                    svc.put("stale", true)
                    existingOkIds.add(sid)
                    out.put(svc)
                } else if (sid in requestedServiceIds) {
                    out.put(errorService(context, sid, errorMessage))
                } else {
                    out.put(svc)
                }
            }

            for (sid in requestedServiceIds) {
                if (sid !in seenIds && sid !in existingOkIds) {
                    out.put(errorService(context, sid, errorMessage))
                    seenIds.add(sid)
                }
            }

            doc.put("services", out)
            try {
                writeWidgetDocAtomic(context, doc)
            } catch (_: Exception) {
                // 保持静默降级,避免广播线程抛未捕获异常。
            }
        }

        private fun relaySnapshotService(
            context: Context,
            serviceId: String,
            cfg: JSONObject,
            status: JSONObject
        ): JSONObject {
            val fallbackBase = serviceBase(context, serviceId)
            val baseTitle = stringOr(cfg, "title", stringOr(fallbackBase, "title", "用量"))
            val base = fallbackBase
                .put("title", displayTitle(serviceId, baseTitle))
                .put("accent", stringOr(cfg, "accent", stringOr(fallbackBase, "accent", "#8E8E93")))
            return when (status.optString("kind", "")) {
                "ok", "stale" -> {
                    val usage = status.optJSONObject("usage")
                        ?: throw IllegalStateException("中转数据格式异常")
                    for (field in listOf("apiInfo", "resetCredits", "codexCredits", "balance", "windows")) base.remove(field)
                    base.put("kind", "ok").put("stale", status.optString("kind", "") == "stale")
                    usage.optJSONObject("apiInfo")?.let { base.put("apiInfo", it) }
                    usage.optJSONObject("resetCredits")?.let { base.put("resetCredits", it) }
                    if (cfg.optString("fetcher") == "codexWham" && (cfg.optJSONObject("display")?.optBoolean("balance", true) ?: true)) {
                        base.put("codexCredits", usage.optJSONObject("codexCredits") ?: JSONObject.NULL)
                    }
                    optionalString(usage, "plan")?.let { base.put("plan", it) }
                    val balance = usage.optJSONObject("balance")
                    if (balance != null) {
                        val outBalance = JSONObject()
                            .put("balance", safeDouble(balance, "balance", 0.0))
                            .put("used", safeDouble(balance, "used", 0.0))
                            .put("currency", stringOr(balance, "currency", "$"))
                        if (balance.has("requestCount") && !balance.isNull("requestCount")) {
                            outBalance.put("requestCount", balance.optLong("requestCount", 0L))
                        }
                        base.put("balance", outBalance)
                    } else {
                        val windows = JSONArray()
                        val rawWindows = usage.optJSONArray("windows") ?: JSONArray()
                        for (i in 0 until rawWindows.length()) {
                            val win = rawWindows.optJSONObject(i) ?: continue
                            val out = JSONObject()
                                .put("label", stringOr(win, "label", ""))
                                .put("pct", safeDouble(win, "pct", 0.0))
                            optionalString(win, "resetAt")?.let { isoMs(it)?.let { ms -> out.put("resetAtMs", ms) } }
                            windows.put(out)
                        }
                        base.put("windows", windows)
                    }
                    base
                }
                "error" -> base.put("kind", "error")
                    .put("message", stringOr(status, "message", "出错了"))
                else -> base.put("kind", "loading")
            }
        }

        private fun readWidgetDoc(context: Context): JSONObject? {
            return synchronized(WIDGET_FILE_LOCK) {
                val f = File(context.dataDir, "widget.json")
                if (!f.exists()) return@synchronized null
                try {
                    JSONObject(f.readText(Charsets.UTF_8))
                } catch (_: Exception) {
                    null
                }
            }
        }

        private fun widgetDoc(context: Context): JSONObject {
            return readWidgetDoc(context) ?: JSONObject().put("services", JSONArray())
        }

        private fun writeWidgetDocAtomic(context: Context, doc: JSONObject) {
            synchronized(WIDGET_FILE_LOCK) {
                val dir = context.dataDir
                if (!dir.exists()) dir.mkdirs()
                val target = File(dir, "widget.json")
                val tmp = File(dir, ".widget.json.tmp.${Thread.currentThread().id}.${System.nanoTime()}")
                try {
                    tmp.writeText(doc.toString(), Charsets.UTF_8)
                    if (!tmp.renameTo(target)) {
                        tmp.copyTo(target, overwrite = true)
                        tmp.delete()
                    }
                } catch (e: Exception) {
                    try { tmp.delete() } catch (_: Exception) {}
                    throw e
                }
            }
        }

        private fun serviceBase(context: Context, serviceId: String): JSONObject {
            val existing = findService(context, serviceId)
            val title = existing?.let { optionalString(it, "title") } ?: when (serviceId) {
                "claude" -> "Claude"
                "codex" -> "Codex"
                "phanrouter" -> "PhanRouter"
                "phanthy-code" -> "Phanthy Code"
                "deepseek" -> "DeepSeek"
                "openrouter" -> "OpenRouter"
                "antigravity-gemini" -> "Gemini"
                "antigravity-claude" -> "AGY Claude"
                else -> "用量"
            }
            val accent = existing?.let { optionalString(it, "accent") } ?: when (serviceId) {
                "claude" -> "#D97757"
                "codex" -> "#10A37F"
                "phanrouter" -> "#9B8CFF"
                "deepseek" -> "#6CA0FF"
                "openrouter" -> "#B388FF"
                "antigravity-gemini" -> "#669DF6"
                "antigravity-claude" -> "#E88B6B"
                else -> "#8E8E93"
            }
            return JSONObject()
                .put("id", serviceId)
                .put("title", title)
                .put("accent", accent)
        }

        fun errorService(context: Context, serviceId: String, message: String): JSONObject {
            return serviceBase(context, serviceId)
                .put("kind", "error")
                .put("message", message)
        }

        private fun readJson(path: File): JSONObject {
            if (!path.exists()) throw IllegalStateException("缺少凭证文件")
            return JSONObject(path.readText(Charsets.UTF_8))
        }

        private fun httpGet(url: String, headers: Map<String, String>): Pair<JSONObject, Int> {
            val conn = (URL(url).openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = CONNECT_TIMEOUT_MS
                readTimeout = READ_TIMEOUT_MS
                useCaches = false
                // 严禁跟随重定向,防止向外部跳转地址泄露 Authorization Bearer 密钥。
                instanceFollowRedirects = false
                setRequestProperty("User-Agent", "TokenDeck/1.0")
                setRequestProperty("Accept-Encoding", "identity")
                for ((k, v) in headers) setRequestProperty(k, v)
            }
            val status = conn.responseCode
            val body = try {
                val stream = if (status in 200..299) conn.inputStream else conn.errorStream
                stream?.use { input ->
                    val out = ByteArrayOutputStream()
                    val buf = ByteArray(8192)
                    var total = 0
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        total += n
                        if (total > MAX_RESPONSE_BYTES) {
                            throw IllegalStateException("接口返回体过大")
                        }
                        out.write(buf, 0, n)
                    }
                    out.toString("UTF-8")
                }
            } finally {
                conn.disconnect()
            }
            if (status !in 200..299) {
                val parsed = if (!body.isNullOrBlank()) {
                    try { JSONObject(body) } catch (_: Exception) { JSONObject() }
                } else {
                    JSONObject()
                }
                return parsed to status
            }
            if (body.isNullOrBlank()) throw IllegalStateException("接口返回为空")
            return JSONObject(body) to status
        }

        private fun safeDouble(o: JSONObject, key: String, default: Double): Double {
            val v = o.optDouble(key, default)
            return if (v.isFinite()) v else default
        }

        private fun optionalFiniteDouble(o: JSONObject, key: String): Double? {
            if (!o.has(key) || o.isNull(key)) return null
            val v = o.optDouble(key, Double.NaN)
            return if (v.isFinite()) v else null
        }

        private fun stringOr(o: JSONObject, key: String, default: String): String =
            if (o.has(key) && !o.isNull(key)) o.optString(key, "").ifEmpty { default } else default

        private fun optionalString(o: JSONObject, key: String): String? =
            if (o.has(key) && !o.isNull(key)) o.optString(key, "").takeIf { it.isNotEmpty() } else null

        // 兼容 minSdk 24(API 24/25 无 java.time.Instant):使用 GregorianCalendar 解析 ISO-8601 UTC/偏移时间戳。
        internal fun isoMs(raw: String?): Long? {
            if (raw.isNullOrBlank()) return null
            val m = ISO8601_REGEX.matchEntire(raw.trim()) ?: return null
            return try {
                val year = m.groupValues[1].toInt()
                val month = m.groupValues[2].toInt()
                val day = m.groupValues[3].toInt()
                val hour = m.groupValues[4].toInt()
                val minute = m.groupValues[5].toInt()
                val second = m.groupValues[6].toInt()
                val fracRaw = m.groupValues[7]
                val millis = if (fracRaw.isEmpty()) {
                    0
                } else {
                    fracRaw.padEnd(3, '0').substring(0, 3).toInt()
                }
                val tz = m.groupValues[8]
                val offsetMinutes = if (tz == "Z") {
                    0
                } else {
                    val sign = if (tz[0] == '-') -1 else 1
                    val clean = tz.substring(1).replace(":", "")
                    val offH = clean.substring(0, 2).toInt()
                    val offM = clean.substring(2, 4).toInt()
                    sign * (offH * 60 + offM)
                }

                val cal = GregorianCalendar(TimeZone.getTimeZone("UTC"), Locale.US)
                cal.isLenient = false
                cal.clear()
                cal.set(year, month - 1, day, hour, minute, second)
                cal.set(Calendar.MILLISECOND, millis)
                cal.timeInMillis - offsetMinutes * 60_000L
            } catch (_: Exception) {
                null
            }
        }
    }
}

// 双服务 2x2 主屏小组件:上半区和下半区各绑定一个渠道,共用一个刷新按钮。
class UsageDoubleWidgetProvider : AppWidgetProvider() {
    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        when (intent.action) {
            UsageWidgetProvider.ACTION_RENDER -> refreshAll(context)
            ACTION_REFRESH -> {
                val id = intent.getIntExtra(
                    AppWidgetManager.EXTRA_APPWIDGET_ID,
                    AppWidgetManager.INVALID_APPWIDGET_ID
                )
                val requestedIds = if (id == AppWidgetManager.INVALID_APPWIDGET_ID) {
                    UsageWidgetProvider.collectAllWidgetServiceIds(context)
                } else {
                    val prefs = context.getSharedPreferences("usage_widget", Context.MODE_PRIVATE)
                    listOfNotNull(
                        prefs.getString("double_top_$id", null),
                        prefs.getString("double_bottom_$id", null),
                    ).distinct()
                }
                val pending = goAsync()
                Thread {
                    try {
                        UsageWidgetProvider.refreshAllWidgetsInBackground(context, requestedIds)
                    } finally {
                        pending.finish()
                    }
                }.start()
            }
        }
    }

    override fun onUpdate(context: Context, mgr: AppWidgetManager, ids: IntArray) {
        for (id in ids) renderOne(context, mgr, id)
    }

    override fun onDeleted(context: Context, ids: IntArray) {
        val p = context.getSharedPreferences("usage_widget", Context.MODE_PRIVATE).edit()
        for (id in ids) {
            p.remove("double_top_$id")
            p.remove("double_bottom_$id")
            p.remove("double_style_$id")
        }
        p.apply()
    }

    companion object {
        private const val ACTION_REFRESH = "app.usagedashboard.WIDGET_DOUBLE_REFRESH"

        private data class BlockIds(
            val root: Int,
            val header: Int,
            val dot: Int,
            val title: Int,
            val updated: Int,
            val windows: Int,
            val balance: Int,
            val status: Int,
            val balanceValue: Int,
            val balanceSub: Int,
            val rows: IntArray,
            val labels: IntArray,
            val resets: IntArray,
            val pcts: IntArray,
            val bars: IntArray,
        )

        private data class DoubleWidgetStyle(
            val dot: Float,
            val title: Float,
            val updated: Float,
            val label: Float,
            val reset: Float,
            val pct: Float,
            val balance: Float,
            val balanceSub: Float,
            val status: Float,
            val rootHPad: Int,
            val rootVPad: Int,
            val headerBottom: Int,
            val rowGap: Int,
            val refreshSize: Float,
            val refreshPad: Int,
            val barHeight: Float,
        )

        private val TOP = BlockIds(
            R.id.dw_top_block,
            R.id.dw_top_header,
            R.id.dw_top_dot,
            R.id.dw_top_title,
            R.id.dw_top_updated,
            R.id.dw_top_windows,
            R.id.dw_top_balance,
            R.id.dw_top_status,
            R.id.dw_top_bal_value,
            R.id.dw_top_bal_sub,
            intArrayOf(R.id.dw_top_win0, R.id.dw_top_win1),
            intArrayOf(R.id.dw_top_win0_label, R.id.dw_top_win1_label),
            intArrayOf(R.id.dw_top_win0_reset, R.id.dw_top_win1_reset),
            intArrayOf(R.id.dw_top_win0_pct, R.id.dw_top_win1_pct),
            intArrayOf(R.id.dw_top_win0_bar, R.id.dw_top_win1_bar),
        )

        private val BOTTOM = BlockIds(
            R.id.dw_bottom_block,
            R.id.dw_bottom_header,
            R.id.dw_bottom_dot,
            R.id.dw_bottom_title,
            R.id.dw_bottom_updated,
            R.id.dw_bottom_windows,
            R.id.dw_bottom_balance,
            R.id.dw_bottom_status,
            R.id.dw_bottom_bal_value,
            R.id.dw_bottom_bal_sub,
            intArrayOf(R.id.dw_bottom_win0, R.id.dw_bottom_win1),
            intArrayOf(R.id.dw_bottom_win0_label, R.id.dw_bottom_win1_label),
            intArrayOf(R.id.dw_bottom_win0_reset, R.id.dw_bottom_win1_reset),
            intArrayOf(R.id.dw_bottom_win0_pct, R.id.dw_bottom_win1_pct),
            intArrayOf(R.id.dw_bottom_win0_bar, R.id.dw_bottom_win1_bar),
        )

        fun refreshAll(context: Context) {
            val mgr = AppWidgetManager.getInstance(context)
            val cn = ComponentName(context, UsageDoubleWidgetProvider::class.java)
            for (id in mgr.getAppWidgetIds(cn)) renderOne(context, mgr, id)
        }

        private fun widgetStyle(context: Context, id: Int): DoubleWidgetStyle {
            return when (
                context.getSharedPreferences("usage_widget", Context.MODE_PRIVATE)
                    .getString("double_style_$id", "large")
            ) {
                "compact" -> DoubleWidgetStyle(8.5f, 12f, 7.5f, 10.5f, 7.5f, 10.5f, 17f, 9.5f, 10.5f, 9, 6, 2, 3, 22f, 4, 4f)
                "standard" -> DoubleWidgetStyle(9f, 12.5f, 8f, 11f, 8f, 11f, 18f, 10f, 11f, 10, 7, 3, 3, 23f, 4, 4.5f)
                else -> DoubleWidgetStyle(9.5f, 13f, 8.5f, 11.5f, 8.5f, 11.5f, 19f, 10.5f, 11.5f, 11, 7, 3, 4, 24f, 4, 4.5f)
            }
        }

        private fun applyWidgetStyle(context: Context, views: RemoteViews, style: DoubleWidgetStyle) {
            views.setViewPadding(
                R.id.dw_root,
                UsageWidgetProvider.dp(context, style.rootHPad),
                UsageWidgetProvider.dp(context, style.rootVPad),
                UsageWidgetProvider.dp(context, style.rootHPad),
                UsageWidgetProvider.dp(context, style.rootVPad)
            )
            for (ids in listOf(TOP, BOTTOM)) {
                UsageWidgetProvider.setSp(views, ids.dot, style.dot)
                UsageWidgetProvider.setSp(views, ids.title, style.title)
                UsageWidgetProvider.setSp(views, ids.updated, style.updated)
                UsageWidgetProvider.setSp(views, ids.balanceValue, style.balance)
                UsageWidgetProvider.setSp(views, ids.balanceSub, style.balanceSub)
                UsageWidgetProvider.setSp(views, ids.status, style.status)
                views.setViewPadding(ids.header, 0, 0, 0, UsageWidgetProvider.dp(context, style.headerBottom))
                for (i in 0 until 2) {
                    UsageWidgetProvider.setSp(views, ids.labels[i], style.label)
                    UsageWidgetProvider.setSp(views, ids.resets[i], style.reset)
                    UsageWidgetProvider.setSp(views, ids.pcts[i], style.pct)
                    if (i > 0) {
                        views.setViewPadding(ids.rows[i], 0, UsageWidgetProvider.dp(context, style.rowGap), 0, 0)
                    }
                    if (Build.VERSION.SDK_INT >= 31) {
                        views.setViewLayoutHeight(ids.bars[i], style.barHeight, TypedValue.COMPLEX_UNIT_DIP)
                    }
                }
            }
            val refreshPad = UsageWidgetProvider.dp(context, style.refreshPad)
            views.setViewPadding(R.id.dw_refresh, refreshPad, refreshPad, refreshPad, refreshPad)
            if (Build.VERSION.SDK_INT >= 31) {
                views.setViewLayoutWidth(R.id.dw_refresh, style.refreshSize, TypedValue.COMPLEX_UNIT_DIP)
                views.setViewLayoutHeight(R.id.dw_refresh, style.refreshSize, TypedValue.COMPLEX_UNIT_DIP)
                views.setViewLayoutWidth(R.id.dw_refresh_hit, style.refreshSize + 10f, TypedValue.COMPLEX_UNIT_DIP)
                views.setViewLayoutHeight(R.id.dw_refresh_hit, style.refreshSize + 2f, TypedValue.COMPLEX_UNIT_DIP)
            }
        }

        fun renderOne(context: Context, mgr: AppWidgetManager, id: Int) {
            val views = RemoteViews(context.packageName, R.layout.usage_double_widget)
            applyWidgetStyle(context, views, widgetStyle(context, id))

            val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            val refresh = Intent(context, UsageDoubleWidgetProvider::class.java)
                .setAction(ACTION_REFRESH)
                .putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id)
            val refreshPending = PendingIntent.getBroadcast(context, 220_000 + id, refresh, flags)
            views.setOnClickPendingIntent(R.id.dw_refresh, refreshPending)
            views.setOnClickPendingIntent(
                R.id.dw_refresh_hit,
                PendingIntent.getBroadcast(context, 230_000 + id, refresh, flags)
            )

            val prefs = context.getSharedPreferences("usage_widget", Context.MODE_PRIVATE)
            val topId = prefs.getString("double_top_$id", null)
            val bottomId = prefs.getString("double_bottom_$id", null)

            if (topId == null || bottomId == null) {
                val cfg = Intent(context, DoubleWidgetConfigActivity::class.java)
                    .putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id)
                    .setAction("double_cfg_$id")
                views.setOnClickPendingIntent(
                    R.id.dw_root,
                    PendingIntent.getActivity(context, 240_000 + id, cfg, flags)
                )
                showBlockStatus(views, TOP, "用量", "#8E8E93", "点击选择上方渠道")
                showBlockStatus(views, BOTTOM, "2x2", "#8E8E93", "点击选择下方渠道")
                mgr.updateAppWidget(id, views)
                return
            }

            views.setOnClickPendingIntent(R.id.dw_root, refreshPending)
            renderBlock(context, views, TOP, topId)
            renderBlock(context, views, BOTTOM, bottomId)
            mgr.updateAppWidget(id, views)
        }

        private fun renderBlock(context: Context, views: RemoteViews, ids: BlockIds, serviceId: String) {
            val svc = UsageWidgetProvider.findService(context, serviceId)
            if (svc == null) {
                showBlockStatus(views, ids, UsageWidgetProvider.displayTitle(serviceId, "用量"), "#8E8E93", "打开 App 加载数据")
                return
            }
            val titlePrefix = if (svc.optBoolean("isCurrentAccount", false)) "当前 · " else ""
            val title = titlePrefix + UsageWidgetProvider.displayTitle(
                svc.optString("id", ""),
                svc.optString("title", "用量").ifEmpty { "用量" }
            )
            val accent = svc.optString("accent", "#8E8E93").ifEmpty { "#8E8E93" }
            views.setTextViewText(ids.title, title)
            views.setTextColor(ids.dot, try { Color.parseColor(accent) } catch (_: Exception) { Color.GRAY })
            views.setTextViewText(ids.updated, UsageWidgetProvider.updatedText(context))
            views.setTextColor(ids.updated, Color.parseColor("#6E6E73"))

            when (svc.optString("kind", "")) {
                "loading" -> showBlockStatus(views, ids, title, accent, "加载中…")
                "error" -> showBlockStatus(
                    views,
                    ids,
                    title,
                    accent,
                    svc.optString("message", "出错了").ifEmpty { "出错了" }
                )
                "ok" -> {
                    val balance = svc.optJSONObject("balance")
                    val summary = UsageWidgetProvider.apiSummary(svc.optJSONObject("apiInfo"))
                    if (summary != null) {
                        views.setViewVisibility(ids.windows, View.GONE)
                        views.setViewVisibility(ids.status, View.GONE)
                        views.setViewVisibility(ids.balance, View.VISIBLE)
                        views.setTextViewText(ids.balanceValue, summary.first)
                        views.setTextViewText(ids.balanceSub, summary.second)
                        val quota = svc.optJSONObject("apiInfo")?.optJSONArray("quotas") != null
                        if (quota) {
                            UsageWidgetProvider.setSp(views, ids.balanceValue, 11.5f)
                            UsageWidgetProvider.setSp(views, ids.balanceSub, 11.5f)
                        }
                    } else if (balance != null) {
                        renderBlockBalance(views, ids, balance)
                    } else {
                        renderBlockWindows(views, ids, svc.optJSONArray("windows"))
                    }
                    val note = UsageWidgetProvider.serviceNote(svc)
                    if (note.isNotEmpty()) {
                        views.setViewVisibility(ids.status, View.VISIBLE)
                        views.setTextViewText(ids.status, note)
                        views.setTextColor(ids.status, Color.parseColor(if (svc.optBoolean("stale")) "#D29922" else "#8E8E93"))
                    }
                }
                else -> showBlockStatus(views, ids, title, accent, "无数据")
            }
            UsageWidgetProvider.applyServiceHealth(views, svc, ids.dot, ids.updated, ids.status)
        }

        private fun showBlockStatus(
            views: RemoteViews,
            ids: BlockIds,
            title: String,
            accent: String,
            text: String,
        ) {
            views.setTextViewText(ids.title, title)
            views.setTextColor(ids.dot, try { Color.parseColor(accent) } catch (_: Exception) { Color.GRAY })
            views.setTextViewText(ids.updated, "")
            views.setViewVisibility(ids.windows, View.GONE)
            views.setViewVisibility(ids.balance, View.GONE)
            views.setViewVisibility(ids.status, View.VISIBLE)
            views.setTextViewText(ids.status, text)
            views.setTextColor(ids.status, Color.parseColor("#8E8E93"))
        }

        private fun renderBlockWindows(views: RemoteViews, ids: BlockIds, wins: JSONArray?) {
            views.setViewVisibility(ids.status, View.GONE)
            views.setViewVisibility(ids.balance, View.GONE)
            views.setViewVisibility(ids.windows, View.VISIBLE)
            val n = wins?.length() ?: 0
            if (n == 0) {
                views.setViewVisibility(ids.windows, View.GONE)
                views.setViewVisibility(ids.status, View.VISIBLE)
                views.setTextViewText(ids.status, "无可展示窗口")
                views.setTextColor(ids.status, Color.parseColor("#8E8E93"))
                return
            }
            var rendered = 0
            for (i in 0 until 2) {
                val w = if (i < n) wins?.optJSONObject(i) else null
                if (w != null) {
                    val label = w.optString("label", "")
                    val rawPct = w.optDouble("pct", 0.0)
                    val finitePct = if (rawPct.isFinite()) rawPct else 0.0
                    val pct = Math.round(finitePct).toInt().coerceIn(0, 100)
                    val resetAtMs = w.optLong("resetAtMs", 0L)
                    val unstarted = UsageWidgetProvider.isUnstartedFiveHour(label, finitePct, resetAtMs)
                    views.setViewVisibility(ids.rows[i], View.VISIBLE)
                    views.setTextViewText(ids.labels[i], label)
                    views.setTextViewText(ids.resets[i], if (unstarted) "" else UsageWidgetProvider.countdown(resetAtMs))
                    views.setTextViewText(ids.pcts[i], if (unstarted) "未启" else "$pct%")
                    val tint = if (unstarted) Color.parseColor("#8E8E93") else UsageWidgetProvider.barColor(pct)
                    views.setTextColor(ids.pcts[i], tint)
                    views.setProgressBar(ids.bars[i], 100, pct, false)
                    if (Build.VERSION.SDK_INT >= 31) {
                        views.setColorStateList(ids.bars[i], "setProgressTintList", ColorStateList.valueOf(tint))
                    }
                    rendered++
                } else {
                    views.setViewVisibility(ids.rows[i], View.GONE)
                }
            }
            if (rendered == 0) {
                views.setViewVisibility(ids.windows, View.GONE)
                views.setViewVisibility(ids.status, View.VISIBLE)
                views.setTextViewText(ids.status, "无可展示窗口")
                views.setTextColor(ids.status, Color.parseColor("#8E8E93"))
            }
        }

        private fun renderBlockBalance(views: RemoteViews, ids: BlockIds, b: JSONObject) {
            views.setViewVisibility(ids.status, View.GONE)
            views.setViewVisibility(ids.windows, View.GONE)
            views.setViewVisibility(ids.balance, View.VISIBLE)
            val cur = b.optString("currency", "$").ifEmpty { "$" }
            val rawBal = b.optDouble("balance", 0.0)
            val bal = if (rawBal.isFinite()) rawBal else 0.0
            val rawUsed = b.optDouble("used", 0.0)
            val used = if (rawUsed.isFinite()) rawUsed else 0.0
            views.setTextViewText(ids.balanceValue, "余额 $cur%.2f".format(Locale.US, bal))
            val req = if (b.has("requestCount") && !b.isNull("requestCount")) b.optLong("requestCount", -1L).takeIf { it >= 0L } else null
            val sub = if (req != null) {
                "消耗 $cur%.2f · %,d 次".format(Locale.US, used, req)
            } else {
                "消耗 $cur%.2f".format(Locale.US, used)
            }
            views.setTextViewText(ids.balanceSub, sub)
        }
    }
}
