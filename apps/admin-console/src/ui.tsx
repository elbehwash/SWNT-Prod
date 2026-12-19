import { createContext, useCallback, useContext, useEffect, useRef, useState, type ReactNode } from 'react'
import { ApiError } from './api'
import type { Me } from './types'

// ------------------------------------------------------------------ formatting

const tz = Intl.DateTimeFormat().resolvedOptions().timeZone
const dt = new Intl.DateTimeFormat('en-GB', { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit', timeZone: tz })
const dtYear = new Intl.DateTimeFormat('en-GB', { day: 'numeric', month: 'short', year: 'numeric', hour: '2-digit', minute: '2-digit', timeZone: tz })
const dtFull = new Intl.DateTimeFormat('en-GB', { day: 'numeric', month: 'short', year: 'numeric', hour: '2-digit', minute: '2-digit', second: '2-digit', timeZone: tz, timeZoneName: 'short' })
const day = new Intl.DateTimeFormat('en-GB', { weekday: 'short', day: 'numeric', month: 'short', year: 'numeric', timeZone: 'UTC' })

export const when = (s: string | null | undefined) => {
  if (!s) return '—'
  const d = new Date(s)
  return (d.getFullYear() === new Date().getFullYear() ? dt : dtYear).format(d)
}
export const whenFull = (s: string | null | undefined) => (s ? dtFull.format(new Date(s)) : '—')
/** A business date (yyyy-mm-dd, no time). */
export const businessDay = (s: string) => day.format(new Date(s + 'T00:00:00Z'))
/** Piastres to "EGP 1,234.50". */
export const egp = (p: number | null | undefined) =>
  p == null ? '—' : 'EGP ' + (p / 100).toLocaleString('en', { minimumFractionDigits: 2, maximumFractionDigits: 2 })
export const pct = (a: number, b: number) => (b ? Math.round((a / b) * 1000) / 10 + '%' : '—')
export const label = (s: string) => (s.charAt(0) + s.slice(1).toLowerCase().replaceAll('_', ' ')).replace(/\bswntq\b/i, 'SWNTQ')

// ------------------------------------------------------------------ session + toasts

export const MeContext = createContext<Me | null>(null)
export const useMe = () => useContext(MeContext)

type Toast = { text: string; err?: boolean } | null
const ToastContext = createContext<(t: Toast) => void>(() => {})
export const useToast = () => useContext(ToastContext)

export function ToastHost({ children }: { children: ReactNode }) {
  const [t, setT] = useState<Toast>(null)
  useEffect(() => { if (!t) return; const id = setTimeout(() => setT(null), t.err ? 7000 : 4000); return () => clearTimeout(id) }, [t])
  return (
    <ToastContext.Provider value={setT}>
      {children}
      {t && <div className={'toast' + (t.err ? ' err' : '')} role="status">{t.text}</div>}
    </ToastContext.Provider>
  )
}

export const errText = (e: unknown) => (e instanceof ApiError || e instanceof Error ? e.message : String(e))

/** Loads data and reloads on demand. */
export function useLoad<T>(fn: () => Promise<T>, deps: unknown[]) {
  const [data, setData] = useState<T | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [n, setN] = useState(0)
  useEffect(() => {
    let live = true
    fn().then(d => { if (live) { setData(d); setError(null) } }, e => { if (live) setError(errText(e)) })
    return () => { live = false }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [...deps, n])
  return { data, error, reload: useCallback(() => setN(x => x + 1), []) }
}

/** Runs an action, shows its outcome, and returns whether it worked. */
export function useAction() {
  const toast = useToast()
  const [busy, setBusy] = useState(false)
  const run = async (fn: () => Promise<unknown>, ok?: string) => {
    setBusy(true)
    try { await fn(); if (ok) toast({ text: ok }); return true }
    catch (e) { toast({ text: errText(e), err: true }); return false }
    finally { setBusy(false) }
  }
  return { busy, run }
}

// ------------------------------------------------------------------ pieces

export const Pill = ({ v, text }: { v: string; text?: string }) => <span className={'pill ' + v}>{text ?? label(v)}</span>
export const EnvBadge = ({ env }: { env: string }) => <span className={'env ' + env}>{env === 'LIVE' ? 'Live' : 'Sandbox'}</span>
export const Loading = ({ error }: { error?: string | null }) =>
  error ? <div className="banner err">{error}</div> : <p className="muted">Loading…</p>

export function Modal({ open, title, onClose, children }: { open: boolean; title: string; onClose: () => void; children: ReactNode }) {
  const ref = useRef<HTMLDialogElement>(null)
  useEffect(() => { const d = ref.current; if (!d) return; if (open && !d.open) d.showModal(); if (!open && d.open) d.close() }, [open])
  return (
    <dialog ref={ref} onClose={onClose} aria-labelledby="dlg-title">
      {open && <div className="stack"><h2 id="dlg-title">{title}</h2>{children}</div>}
    </dialog>
  )
}

export function Json({ value }: { value: unknown }) {
  return <pre>{value == null ? '—' : typeof value === 'string' ? value : JSON.stringify(value, null, 2)}</pre>
}

export function Copy({ text }: { text: string }) {
  const toast = useToast()
  return <button onClick={() => navigator.clipboard.writeText(text).then(() => toast({ text: 'Copied' }), () => toast({ text: 'Copy was blocked here; select the text instead', err: true }))}>Copy</button>
}
