// Talks to the backend. The access token lives in memory only (never in storage), so closing or
// reloading the tab signs the user out; it is renewed while the user is active.

declare const __DEMO__: boolean
export const DEMO = __DEMO__

export class ApiError extends Error {
  constructor(public status: number, public code: string, message: string) { super(message) }
}

let token: string | null = null
let onSignedOut: () => void = () => {}

export function setToken(t: string | null) { token = t }
export function whenSignedOut(fn: () => void) { onSignedOut = fn }

type Method = 'GET' | 'POST'

export async function api<T>(method: Method, path: string, body?: unknown): Promise<T> {
  const headers: Record<string, string> = { Accept: 'application/json' }
  if (body !== undefined) headers['Content-Type'] = 'application/json'
  if (token) headers.Authorization = 'Bearer ' + token
  const init: RequestInit = { method, headers, body: body === undefined ? undefined : JSON.stringify(body), credentials: 'omit', cache: 'no-store' }
  const res = DEMO ? await (await import('./demo')).demoFetch(path, init) : await fetch(path, init)
  const text = await res.text()
  const data = text ? (res.headers.get('Content-Type')?.includes('json') || text.startsWith('{') || text.startsWith('[') ? JSON.parse(text) : text) : null
  if (!res.ok) {
    const err = (data && typeof data === 'object' && 'error' in data ? (data as { error: { code: string; message: string } }).error : null)
    if (res.status === 401 && token) { token = null; onSignedOut() }
    throw new ApiError(res.status, err?.code ?? 'http_' + res.status, err?.message ?? (res.status === 403 ? 'You do not have permission for this' : 'Something went wrong (' + res.status + ')'))
  }
  return data as T
}

export const get = <T,>(path: string) => api<T>('GET', path)
export const post = <T,>(path: string, body: unknown = {}) => api<T>('POST', path, body)
