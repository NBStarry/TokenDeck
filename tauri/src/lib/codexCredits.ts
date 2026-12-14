import type { CodexCredits } from './types';

export function creditAmount(info?: CodexCredits | null): string {
  if (info?.unlimited === true) return '不限额';
  const value = info?.balance;
  if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) return '暂不可用';
  return value.toLocaleString(undefined, { maximumSignificantDigits: 15 }) + ' credits';
}
export function creditText(info?: CodexCredits | null): string {
  return '剩余额度 · ' + creditAmount(info);
}
export function creditSummary(info?: CodexCredits | null): string {
  const amount = creditAmount(info);
  return info?.unlimited === true ? '不限额' : amount === '暂不可用' ? '剩余额度暂不可用' : '余' + amount;
}
export function creditInline(info?: CodexCredits | null): string {
  const amount = creditAmount(info);
  return info?.unlimited === true ? '额度不限额' : amount === '暂不可用' ? '额度暂不可用' : '余' + amount;
}
