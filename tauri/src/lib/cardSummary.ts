import type { ServiceStatus, ServiceDisplayOptions, Usage } from './types';
import {
  THEME_COLORS,
  barColor,
  isFiveHourWindow,
  isUnstartedFiveHourWindow,
  isWeeklyWindow,
} from './theme';

export interface CollapsedQuotaBrief {
  label: string;
  valueText: string;
  tooltipText: string;
  valueColor: string;
  tabular: boolean;
}

export interface SummarySegment {
  label?: string;
  value: string;
  color?: string;
  tabular?: boolean;
  isPrefix?: boolean;
  tightLabel?: boolean;
  weight?: 'regular' | 'medium' | 'semibold';
  fontSize?: 11 | 12;
  separator?: 'pipe' | 'slash' | 'dot';
}

function formatMoney(value: number): string {
  return Number.isFinite(value) ? value.toFixed(2) : '--';
}

function formatCompactPercent(percent: number): string {
  const clamped = Math.min(100, Math.max(0, percent));
  const rounded = Math.round(clamped * 10) / 10;
  return `${Number.isInteger(rounded) ? String(rounded) : rounded.toFixed(1)}%`;
}

function quotaUsedPercent(quota: { used: number; total: number }): number | null {
  if (!Number.isFinite(quota.used) || !Number.isFinite(quota.total) || quota.total <= 0) {
    return null;
  }
  const raw = (quota.used / quota.total) * 100;
  if (!Number.isFinite(raw)) return null;
  return Math.min(100, Math.max(0, raw));
}

function quotaShortName(quota: { id: string; name: string }): string {
  if (quota.id === 'cloud_desktop') return '云';
  if (quota.id === 'non_cloud') return '本地';
  return quota.name;
}

function shortWindowLabel(label: string): string {
  if (isFiveHourWindow({ label })) return '5时';
  if (isWeeklyWindow({ label })) return '周';
  return label;
}

/**
 * Compact header quota briefs for collapsed subscription and dual-pool cards.
 * Mirrors macOS ServiceCardView.collapsedQuotaBriefs: no Codex credits, no redundant "缓存 · " prefix.
 */
export function collapsedQuotaBriefs(
  status: ServiceStatus,
  display: ServiceDisplayOptions
): CollapsedQuotaBrief[] {
  if (status.kind !== 'ok' && status.kind !== 'stale') {
    return [];
  }
  const usage = status.usage;
  if (usage.apiInfo?.quotas) {
    if (!display.used) return [];
    return usage.apiInfo.quotas.map((quota) => {
      const label = quotaShortName(quota);
      const percent = quotaUsedPercent(quota);
      if (percent == null) {
        return {
          label,
          valueText: '未知',
          tooltipText: `${label} 比例不可用`,
          valueColor: THEME_COLORS.subGray,
          tabular: false,
        };
      }
      const valueText = formatCompactPercent(percent);
      return {
        label,
        valueText,
        tooltipText: `${label} ${valueText}`,
        valueColor: barColor(percent),
        tabular: true,
      };
    });
  }

  const visibleWindows = usage.windows.filter((w) => {
    if (isFiveHourWindow(w)) return display.fiveHour;
    if (isWeeklyWindow(w)) return display.weekly;
    return true;
  });

  return visibleWindows.map((w) => {
    const label = shortWindowLabel(w.label);
    if (isUnstartedFiveHourWindow(w)) {
      return {
        label,
        valueText: '未启',
        tooltipText: `${label} 未启`,
        valueColor: THEME_COLORS.subGray,
        tabular: false,
      };
    }
    if (!Number.isFinite(w.pct)) {
      return {
        label,
        valueText: '未知',
        tooltipText: `${label} 比例不可用`,
        valueColor: THEME_COLORS.subGray,
        tabular: false,
      };
    }
    const clamped = Math.min(100, Math.max(0, w.pct));
    const valueText = `${Math.round(clamped)}%`;
    return {
      label,
      valueText,
      tooltipText: `${label} ${valueText}`,
      valueColor: barColor(w.pct),
      tabular: true,
    };
  });
}

function usageSegments(
  usage: Usage,
  display: ServiceDisplayOptions,
  accent?: string
): SummarySegment[] {
  const moneyColor = accent ?? '#FFFFFF';
  const info = usage.apiInfo;
  if (info?.quotas) {
    if (!display.used) {
      return [{ value: '额度已隐藏', color: THEME_COLORS.subGray, weight: 'regular', fontSize: 11 }];
    }
    const parts: SummarySegment[] = info.quotas.map((q) => {
      const label = quotaShortName(q);
      const percent = quotaUsedPercent(q);
      if (percent == null) {
        return {
          label,
          value: '比例不可用',
          color: THEME_COLORS.subGray,
          weight: 'semibold',
          fontSize: 11,
          separator: 'dot',
        };
      }
      return {
        label,
        value: formatCompactPercent(percent),
        color: barColor(percent),
        tabular: true,
        weight: 'semibold',
        fontSize: 11,
        separator: 'dot',
      };
    });
    return parts.length > 0
      ? parts
      : [{ value: '额度已隐藏', color: THEME_COLORS.subGray, weight: 'regular', fontSize: 11 }];
  }

  if (info?.openRouter) {
    const router = info.openRouter;
    const scope = router.scope === 'account' ? '账户' : 'Key';
    if (display.balance) {
      if (router.remaining != null && Number.isFinite(router.remaining)) {
        return [
          {
            label: `${scope}余$`,
            value: formatMoney(router.remaining),
            color: accent ?? THEME_COLORS.openRouter,
            tabular: true,
            tightLabel: true,
            weight: 'regular',
            fontSize: 11,
          },
        ];
      }
      return [
        {
          label: scope,
          value: router.limit == null ? '未设限额' : '额度未知',
          color: THEME_COLORS.subGray,
          tightLabel: true,
          weight: 'regular',
          fontSize: 11,
        },
      ];
    }
    if (display.used) {
      return [
        {
          label: `${scope}用$`,
          value: formatMoney(router.used),
          color: THEME_COLORS.subGray,
          tabular: true,
          tightLabel: true,
          weight: 'regular',
          fontSize: 11,
        },
      ];
    }
    return [{ value: '额度已隐藏', color: THEME_COLORS.subGray, weight: 'regular', fontSize: 11 }];
  }

  if (info?.balances) {
    const segments: SummarySegment[] = [];
    if (info.isAvailable === false) {
      segments.push({
        value: '不可用',
        color: THEME_COLORS.amber,
        isPrefix: true,
        weight: 'regular',
        fontSize: 11,
      });
    }
    if (!display.balance) {
      segments.push({ value: '余额已隐藏', color: THEME_COLORS.subGray, weight: 'regular', fontSize: 11 });
      return segments;
    }
    if (info.balances.length === 0) {
      segments.push({ value: '余额未知', color: THEME_COLORS.subGray, weight: 'regular', fontSize: 11 });
      return segments;
    }
    for (const b of info.balances) {
      segments.push({
        label: b.currency,
        value: formatMoney(b.total),
        color: accent ?? THEME_COLORS.deepseek,
        tabular: true,
        tightLabel: false,
        weight: 'regular',
        fontSize: 11,
        separator: 'slash',
      });
    }
    return segments;
  }

  if (info?.models) {
    return [{ value: '暂无额度查询', color: THEME_COLORS.subGray, weight: 'regular', fontSize: 11 }];
  }

  if (usage.balance) {
    if (!display.balance) {
      return [{ value: '余额已隐藏', color: THEME_COLORS.subGray, weight: 'regular', fontSize: 12 }];
    }
    return [
      {
        label: `余${usage.balance.currency}`,
        value: formatMoney(usage.balance.balance),
        color: moneyColor,
        tabular: true,
        tightLabel: true,
        weight: 'regular',
        fontSize: 11,
      },
    ];
  }

  const visibleWindows = usage.windows.filter((w) => {
    if (isFiveHourWindow(w)) return display.fiveHour;
    if (isWeeklyWindow(w)) return display.weekly;
    return true;
  });

  const parts: SummarySegment[] = visibleWindows.map((w) => {
    const label = shortWindowLabel(w.label);
    if (isUnstartedFiveHourWindow(w)) {
      return {
        label,
        value: '未启',
        color: THEME_COLORS.subGray,
        tabular: false,
        weight: 'medium',
        fontSize: 11,
        separator: 'pipe',
      };
    }
    if (!Number.isFinite(w.pct)) {
      return {
        label,
        value: '比例不可用',
        color: THEME_COLORS.subGray,
        tabular: false,
        weight: 'semibold',
        fontSize: 11,
        separator: 'pipe',
      };
    }
    const clamped = Math.min(100, Math.max(0, w.pct));
    return {
      label,
      value: `${Math.round(clamped)}%`,
      color: barColor(w.pct),
      tabular: true,
      weight: 'semibold',
      fontSize: 11,
      separator: 'pipe',
    };
  });

  if (parts.length > 0) {
    return parts;
  }

  if (usage.resetCredits) {
    return [
      {
        label: '重置券',
        value: `${usage.resetCredits.availableCount}次`,
        color: THEME_COLORS.labelGray,
        tabular: true,
        weight: 'regular',
        fontSize: 11,
      },
    ];
  }

  return [{ value: '无可展示内容', color: THEME_COLORS.subGray, weight: 'regular', fontSize: 12 }];
}

export function cardSummarySegments(
  status: ServiceStatus,
  display: ServiceDisplayOptions,
  _isCodex = false,
  accent?: string
): SummarySegment[] {
  if (status.kind === 'loading') {
    return [{ value: '加载中…', color: THEME_COLORS.subGray, weight: 'regular', fontSize: 12 }];
  }
  if (status.kind === 'error') {
    return [{ value: '加载失败', color: THEME_COLORS.red, weight: 'regular', fontSize: 12 }];
  }
  const body = usageSegments(status.usage, display, accent);
  if (status.kind === 'stale') {
    return [
      { value: '缓存', color: THEME_COLORS.amber, isPrefix: true, weight: 'regular', fontSize: 11 },
      ...body,
    ];
  }
  return body;
}

function formatSegmentText(seg: SummarySegment): string {
  if (!seg.label) return seg.value;
  return seg.tightLabel ? `${seg.label}${seg.value}` : `${seg.label} ${seg.value}`;
}

export function cardSummary(
  status: ServiceStatus,
  display: ServiceDisplayOptions,
  isCodex = false,
  accent?: string
): string {
  const segments = cardSummarySegments(status, display, isCodex, accent);
  const prefixes = segments.filter((s) => s.isPrefix).map((s) => s.value);
  const items = segments.filter((s) => !s.isPrefix);
  const sep = items[0]?.separator === 'slash' ? ' / ' : items[0]?.separator === 'dot' ? ' · ' : ' | ';
  const body = items.map(formatSegmentText).join(sep);
  return prefixes.length > 0 ? `${prefixes.join(' · ')} · ${body}` : body;
}
