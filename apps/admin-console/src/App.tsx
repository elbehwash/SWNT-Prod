import { useEffect, useRef, useState } from 'react'
import { DEMO, get, post, setToken, whenSignedOut } from './api'
import Integration from './Integration'
import Login from './Login'
import { Approvals, Audit, Home, Staff, Verifications } from './pages'
import type { Change, Session, Summary } from './types'
import { MeContext, ToastHost, useLoad } from './ui'

type View = { page: 'home' | 'approvals' | 'audit' | 'staff' | 'verifications' } | { page: 'integration'; key: string }

export default function App() {
  const [session, setSession] = useState<Session | null>(null)
  useEffect(() => whenSignedOut(() => setSession(null)), [])
  const start = (s: Session) => { setToken(s.accessToken); setSession(s) }
  return <ToastHost>{session ? <Shell session={session} setSession={setSession} /> : <Login onSession={start} />}</ToastHost>
}

function Shell({ session, setSession }: { session: Session; setSession: (s: Session | null) => void }) {
  const [view, setView] = useState<View>({ page: 'home' })
  const list = useLoad(() => get<Summary[]>('/v1/admin/integrations'), [])
  const pending = useLoad(() => get<Change[]>('/v1/admin/changes?status=PENDING'), [])
  const lastActive = useRef(Date.now())
  const me = session.me

  // Renew the 15-minute token while the person is using the console; sign out after 30 idle minutes.
  useEffect(() => {
    const mark = () => { lastActive.current = Date.now() }
    for (const ev of ['pointerdown', 'keydown']) window.addEventListener(ev, mark)
    const id = setInterval(async () => {
      if (Date.now() - lastActive.current > 30 * 60_000) { setToken(null); setSession(null); return }
      try { const s = await post<Session>('/v1/console-auth/refresh'); setToken(s.accessToken) } catch { /* 401 signs out */ }
    }, 10 * 60_000)
    return () => { clearInterval(id); for (const ev of ['pointerdown', 'keydown']) window.removeEventListener(ev, mark) }
  }, [setSession])

  const changed = () => { list.reload(); pending.reload() }
  const signOut = async () => { try { await post('/v1/console-auth/sign-out') } catch { /* already gone */ } setToken(null); setSession(null) }
  const nav = (v: View) => { setView(v); changed() }
  const here = (v: View) => (v.page === view.page && (v.page !== 'integration' || (view.page === 'integration' && view.key === v.key)) ? 'page' : undefined)
  const waiting = pending.data?.length ?? 0

  return (
    <MeContext.Provider value={me}>
      <div className="shell">
        <header className="top">
          <span className="mark">SWNTQ <b>Console</b></span>
          {DEMO && <span className="small" style={{ opacity: 0.8 }}>Demo data</span>}
          <div className="who">
            <span>{me.displayName} · {me.role.toLowerCase()}</span>
            <button onClick={signOut}>Sign out</button>
          </div>
        </header>
        <nav className="side" aria-label="Sections">
          <button aria-current={here({ page: 'home' })} onClick={() => nav({ page: 'home' })}>Overview</button>
          <div className="group">Integrations</div>
          {(list.data ?? []).map(i => (
            <button key={i.key} aria-current={here({ page: 'integration', key: i.key })} onClick={() => nav({ page: 'integration', key: i.key })}>
              {i.name}<span className={'pill ' + i.health.level} style={{ border: 0, padding: 0 }} aria-label={i.health.level} />
            </button>
          ))}
          <div className="group">Control</div>
          <button aria-current={here({ page: 'approvals' })} onClick={() => nav({ page: 'approvals' })}>Approvals{waiting > 0 && <span className="count">{waiting}</span>}</button>
          <button aria-current={here({ page: 'verifications' })} onClick={() => nav({ page: 'verifications' })}>Businesses</button>
          <button aria-current={here({ page: 'audit' })} onClick={() => nav({ page: 'audit' })}>Audit log</button>
          <button aria-current={here({ page: 'staff' })} onClick={() => nav({ page: 'staff' })}>Staff</button>
        </nav>
        <main>
          {view.page === 'home' && <Home list={list.data} error={list.error} open={k => nav({ page: 'integration', key: k })} pending={waiting} openApprovals={() => nav({ page: 'approvals' })} />}
          {view.page === 'integration' && <Integration key={view.key} k={view.key} onChanged={changed} />}
          {view.page === 'approvals' && <Approvals onChanged={changed} />}
          {view.page === 'verifications' && <Verifications />}
          {view.page === 'audit' && <Audit />}
          {view.page === 'staff' && <Staff />}
        </main>
      </div>
    </MeContext.Provider>
  )
}
