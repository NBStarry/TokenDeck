// Theme utilities: WCAG AA dark-surface colors, routing tier tokens,
// time formatting, reset countdown, and 5h unstarted window helpers.

import type { RoutingTier, ServiceConfig, UsageWindow } from './types';

export const THEME_COLORS = {
  cardBg: 'rgba(28, 28, 30, 0.9)',
  labelGray: '#D8D8DA',
  subGray: '#8E8E93',
  // Brightened from #6E6E73 for WCAG AA contrast on #1C1C1E surface.
  footGray: '#86868B',
  green: '#3FB950',
  blue: '#58A6FF',
  amber: '#D29922',
  orange: '#FF9F0A',
  red: '#F85149',
  gemini: '#669DF6',
  agyClaude: '#E88B6B',
  openRouter: '#B388FF',
  phanRouter: '#9B8CFF',
  deepseek: '#6CA0FF',
  codex: '#10A37F',
} as const;

// Upgrade dark-surface accents that fail WCAG AA contrast on #1C1C1E.
const ACCENT_CONTRAST_MAP: Record<string, string> = {
  '#A78BFA': THEME_COLORS.openRouter,
  '#7C5CFC': THEME_COLORS.phanRouter,
  '#4D6BFE': THEME_COLORS.deepseek,
};

const DEFAULT_ID_ACCENTS: Record<string, string> = {
  'antigravity-gemini': THEME_COLORS.gemini,
  'antigravity-claude': THEME_COLORS.agyClaude,
  openrouter: THEME_COLORS.openRouter,
  phanrouter: THEME_COLORS.phanRouter,
  deepseek: THEME_COLORS.deepseek,
};

export function displayAccent(accent: string | null | undefined, serviceId?: string): string {
  const normalized = (accent ?? '').trim().toUpperCase();
  if (normalized && ACCENT_CONTRAST_MAP[normalized]) {
    return ACCENT_CONTRAST_MAP[normalized];
  }
  if (serviceId && DEFAULT_ID_ACCENTS[serviceId]) {
    if (!normalized || normalized === '#8E8E93') {
      return DEFAULT_ID_ACCENTS[serviceId];
    }
  }
  return accent && accent.trim() ? accent : THEME_COLORS.subGray;
}

// Match macOS Theme.brandColor across Windows, Android, and web preview.
export function brandColor(
  config: Pick<ServiceConfig, 'id' | 'title' | 'accent' | 'fetcher'>
): string {
  const id = (config.id ?? '').trim().toLowerCase();
  const isPhanRouter =
    id === 'phanrouter' || (config.title ?? '').trim().toLowerCase() === 'phanrouter';
  switch (config.fetcher) {
    case 'codexWham':
      return '#FFFFFF';
    case 'claudeOauth':
      return '#D97757';
    case 'antigravityLocal':
      if (id === 'antigravity-claude') return THEME_COLORS.agyClaude;
      if (id === 'antigravity-gemini') return THEME_COLORS.gemini;
      return displayAccent(config.accent, config.id);
    case 'phanthyCode':
      return '#27BFAE';
    case 'deepseek':
      return THEME_COLORS.deepseek;
    case 'openRouter':
      return THEME_COLORS.openRouter;
    case 'yicloud':
      return '#8B5CF6';
    case 'yichuan':
      return '#0EA5E9';
    case 'newAPI':
      return isPhanRouter ? THEME_COLORS.phanRouter : displayAccent(config.accent, config.id);
    default:
      if (id === 'antigravity-claude') return THEME_COLORS.agyClaude;
      if (id === 'antigravity-gemini') return THEME_COLORS.gemini;
      if (id === 'openrouter') return THEME_COLORS.openRouter;
      if (isPhanRouter) return THEME_COLORS.phanRouter;
      return displayAccent(config.accent, config.id);
  }
}

// barColor returns a hex color for a usage percentage (used %).
// >=90 → red (#F85149), >=75 → amber (#D29922), else green (#3FB950).
export function barColor(pct: number): string {
  if (pct >= 90) return THEME_COLORS.red;
  if (pct >= 75) return THEME_COLORS.amber;
  return THEME_COLORS.green;
}

export function tierColor(tier: RoutingTier | string | null | undefined): string {
  switch (tier) {
    case 'SURPLUS':
      return THEME_COLORS.green;
    case 'NORMAL':
      return THEME_COLORS.blue;
    case 'THROTTLED':
      return THEME_COLORS.amber;
    case 'CRITICAL':
      return THEME_COLORS.red;
    default:
      return THEME_COLORS.footGray;
  }
}

export function tierLabel(tier: RoutingTier | string | null | undefined): string {
  switch (tier) {
    case 'SURPLUS':
      return '过剩';
    case 'NORMAL':
      return '正常';
    case 'THROTTLED':
      return '偏紧';
    case 'CRITICAL':
      return '熔断';
    default:
      return '未接入';
  }
}

export function isFiveHourWindow(w: Pick<UsageWindow, 'label'>): boolean {
  const label = w.label.trim();
  return (
    label === '5 小时' ||
    label === '5小时' ||
    label === '5h' ||
    label === '5时' ||
    label.startsWith('5 ') ||
    label.startsWith('5小')
  );
}

export function isWeeklyWindow(w: Pick<UsageWindow, 'label'>): boolean {
  return w.label.includes('周');
}

// 5h unstarted state (Unified Contract #11): 5h window with pct == 0 && resetAt == null.
export function isUnstartedFiveHourWindow(w: UsageWindow): boolean {
  return isFiveHourWindow(w) && w.pct === 0 && (w.resetAt == null || w.resetAt === '');
}

// hm formats a Date (or ISO string) as HH:mm (24-hour, zero-padded).
// Defensive: returns "--:--" when null/invalid so Svelte rendering never throws.
export function hm(date: Date | string | null | undefined): string {
  if (date == null) return '--:--';
  const d = typeof date === 'string' ? new Date(date) : date;
  if (Number.isNaN(d.getTime())) return '--:--';
  const h = String(d.getHours()).padStart(2, '0');
  const m = String(d.getMinutes()).padStart(2, '0');
  return `${h}:${m}`;
}

// resetCountdown formats the time remaining until an ISO date string (or Date):
// - >=24h: "重置 X天Y小时后"
// - 1h..24h: "重置 Xh Ym 后"
// - <1h: "重置 Ym 后"
// Returns an empty string if the date is in the past or falsy.
export function resetCountdown(isoOrDate: string | Date | null | undefined, nowMs = Date.now()): string {
  if (!isoOrDate) return '';
  const target = typeof isoOrDate === 'string' ? new Date(isoOrDate) : isoOrDate;
  const targetMs = target.getTime();
  if (!Number.isFinite(targetMs)) return '';
  const diffMs = targetMs - nowMs;
  if (diffMs <= 0) return '';
  const totalMinutes = Math.floor(diffMs / 60_000);
  const hours = Math.floor(totalMinutes / 60);
  const minutes = totalMinutes % 60;
  if (hours >= 24) {
    const days = Math.floor(hours / 24);
    const remHours = hours % 24;
    return `重置 ${days}天${remHours}小时后`;
  }
  if (hours >= 1) {
    return `重置 ${hours}h ${minutes}m 后`;
  }
  return `重置 ${minutes}m 后`;
}
