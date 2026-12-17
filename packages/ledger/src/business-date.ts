/** The business day of an instant in Cairo time, as YYYY-MM-DD. The daily
 * cut-off is 23:59 Africa/Cairo (Phase 4, settlement). */
export function businessDate(at: Date = new Date(), timeZone = 'Africa/Cairo'): string {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(at);
  const get = (t: string) => parts.find((p) => p.type === t)!.value;
  return `${get('year')}-${get('month')}-${get('day')}`;
}
