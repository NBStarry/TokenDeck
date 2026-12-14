import { creditSummary } from './codexCredits';
import type { ServiceStatus, ServiceDisplayOptions, Usage } from './types';
import {
  THEME_COLORS,
  barColor,
  isFiveHourWindow,
  isUnstartedFiveHourWindow,
  isWeeklyWindow,
} from './theme';

export interface SummarySegment {
  label?: string;
  value: string;
  color?: string;
  tabular?: boolean;
  isPrefix?: boolean;
}

function formatNumber(value: number): string {
  return value.toLocaleString(undefined, {
    maximumFractionDigits: 1,
    notation: value >= 10000 ? 'compact' : 'standard',
  });
}

function formatMoney(value: number): string {
  return value.toFixed(2);
}

function shortWindowLabel(label: string): string {
  if (isFiveHourWindow({ label })) return '5时';
  if (isWeeklyWindow({ label })) return '周';
  return label;
}

function usageSegments(
  usage: Usage,
  display: ServiceDisplayOptions,
  isCodex: boolean
): SummarySegment[] {
  const info = usage.apiInfo;
  if (info?.quotas) {
    const parts: SummarySegment[] = [];
    for (const q of info.quotas) {
      const name = q.id === 'cloud_desktop' ? '云' : q.id === 'non_cloud' ? '非云' : q.name;
      if (display.balance) {
        parts.push({ value: `${name}余${formatNumber(q.remaining)}`, tabular: true });
      } else if (display.used) {
        parts.push({ value: `${name}用${formatNumber(q.used)}`, tabular: true });
      }
    }
    return parts.length > 0 ? parts : [{ value: '额度已隐藏', color: THEME_COLORS.subGray }];
  }

  if (info?.openRouter) {
    const router = info.openRouter;
    const scope = router.scope === 'account' ? '账户' : 'Key';
    if (display.balance) {
      if (router.remaining != null && Number.isFinite(router.remaining)) {
        return [{ label: `${scope}余`, value: `$${formatMoney(router.remaining)}`, tabular: true }];
      }
      return [
        {
          value: router.limit == null ? `${scope}未设限额` : `${scope}额度未知`,
          color: THEME_COLORS.subGray,
        },
      ];
    }
    if (display.used) {
      return [{ label: `${scope}用`, value: `$${formatMoney(router.used)}`, tabular: true }];
    }
    return [{ value: '额度已隐藏', color: THEME_COLORS.subGray }];
  }

  if (info?.balances) {
    const segments: SummarySegment[] = [];
    if (info.isAvailable === false) {
      segments.push({ value: '不可用', color: THEME_COLORS.amber, isPrefix: true });
    }
    if (!display.balance) {
      segments.push({ value: '余额已隐藏', color: THEME_COLORS.subGray });
      return segments;
    }
    if (info.balances.length === 0) {
      segments.push({ value: '余额未知', color: THEME_COLORS.subGray });
      return segments;
    }
    for (const b of info.balances) {
      segments.push({
        label: b.currency,
        value: formatMoney(b.total),
        tabular: true,
      });
    }
    return segments;
  }

  if (info?.models) {
    return [{ value: '暂无额度查询', color: THEME_COLORS.subGray }];
  }

  if (usage.balance) {
    if (!display.balance) {
      return [{ value: '余额已隐藏', color: THEME_COLORS.subGray }];
    }
    return [
      {
        value: `余${usage.balance.currency}${formatMoney(usage.balance.balance)}`,
        tabular: true,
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
      };
    }
    const pct = Number.isFinite(w.pct) ? Math.round(Math.min(100, Math.max(0, w.pct))) : 0;
    return {
      label,
      value: `${pct}%`,
      color: barColor(pct),
      tabular: true,
    };
  });

  if (isCodex && display.balance) {
    parts.push({
      value: creditSummary(usage.codexCredits),
      color: THEME_COLORS.subGray,
      tabular: true,
    });
  }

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
      },
    ];
  }

  return [{ value: '无可展示内容', color: THEME_COLORS.subGray }];
}

export function cardSummarySegments(
  status: ServiceStatus,
  display: ServiceDisplayOptions,
  isCodex = false
): SummarySegment[] {
  if (status.kind === 'loading') {
    return [{ value: '加载中…', color: THEME_COLORS.subGray }];
  }
  if (status.kind === 'error') {
    return [{ value: '加载失败', color: THEME_COLORS.red }];
  }
  const body = usageSegments(status.usage, display, isCodex);
  if (status.kind === 'stale') {
    return [{ value: '缓存', color: THEME_COLORS.amber, isPrefix: true }, ...body];
  }
  return body;
}

function formatSegmentText(seg: SummarySegment): string {
  if (!seg.label) return seg.value;
  // Compact currency/prefix join for OpenRouter (e.g. "账户余$12.34")
  if (seg.label.endsWith('余') || seg.label.endsWith('用')) {
    return `${seg.label}${seg.value}`;
  }
  return `${seg.label} ${seg.value}`;
}

export function cardSummary(
  status: ServiceStatus,
  display: ServiceDisplayOptions,
  isCodex = false
): string {
  const segments = cardSummarySegments(status, display, isCodex);
  const prefixes = segments.filter((s) => s.isPrefix).map((s) => s.value);
  const items = segments.filter((s) => !s.isPrefix).map(formatSegmentText);
  const body = items.join(' | ');
  return prefixes.length > 0 ? `${prefixes.join(' · ')} · ${body}` : body;
}
