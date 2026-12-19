import { useEffect, useState, type FormEvent } from 'react'
import qrcode from 'qrcode-generator'
import { DEMO, post } from './api'
import { errText } from './ui'
import type { LoginStep, Session } from './types'

type Account = { email: string; name: string; role: string; enrolled: boolean }

/** Step 1 email + password; step 2 the authenticator code, or first-time set-up of the authenticator. */
export default function Login({ onSession }: { onSession: (s: Session) => void }) {
  const [email, setEmail] = useState('')
  const [password, setPassword] = useState('')
  const [step, setStep] = useState<LoginStep | null>(null)
  const [code, setCode] = useState('')
  const [newPassword, setNewPassword] = useState('')
  const [error, setError] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const [demo, setDemo] = useState<{ accounts: Account[]; password: string; code: string } | null>(null)

  useEffect(() => {
    if (DEMO) import('./demo').then(d => setDemo({ accounts: d.demoAccounts(), password: d.DEMO_PASSWORD, code: d.DEMO_CODE }))
  }, [])

  const go = async (e: FormEvent, fn: () => Promise<void>) => {
    e.preventDefault(); setBusy(true); setError(null)
    try { await fn() } catch (err) { setError(errText(err)) } finally { setBusy(false) }
  }

  const first = (e: FormEvent) => go(e, async () => { setStep(await post<LoginStep>('/v1/console-auth/login', { email, password })); setCode('') })
  const second = (e: FormEvent) => go(e, async () => {
    const path = step!.next === 'ENROL' ? '/v1/console-auth/enrol' : '/v1/console-auth/mfa'
    const body = step!.next === 'ENROL' ? { ticket: step!.ticket, code, newPassword: step!.mustChangePassword ? newPassword : undefined } : { ticket: step!.ticket, code }
    onSession(await post<Session>(path, body))
  })

  const qr = (uri: string) => { const q = qrcode(0, 'M'); q.addData(uri); q.make(); return q.createDataURL(4, 2) }

  return (
    <div className="signin">
      <div className="card stack">
        <div>
          <div className="mark">SWNTQ <b>Console</b></div>
          <p className="muted small" style={{ margin: 0 }}>Integrations and operations. Staff only; every action is recorded.</p>
        </div>
        {error && <div className="banner err" role="alert">{error}</div>}

        {!step && (
          <form onSubmit={first} className="stack">
            <div><label htmlFor="email">Work email</label><input id="email" type="email" autoComplete="username" value={email} onChange={e => setEmail(e.target.value)} required /></div>
            <div><label htmlFor="password">Password</label><input id="password" type="password" autoComplete="current-password" value={password} onChange={e => setPassword(e.target.value)} required /></div>
            <button className="primary" disabled={busy}>Continue</button>
          </form>
        )}

        {step?.next === 'MFA' && (
          <form onSubmit={second} className="stack">
            <div><label htmlFor="code">Code from your authenticator app</label>
              <input id="code" inputMode="numeric" autoComplete="one-time-code" pattern="\d{6}" maxLength={6} value={code} onChange={e => setCode(e.target.value.replace(/\D/g, ''))} autoFocus required /></div>
            <div className="row"><button className="primary" disabled={busy}>Sign in</button><button type="button" className="link" onClick={() => setStep(null)}>Back</button></div>
          </form>
        )}

        {step?.next === 'ENROL' && (
          <form onSubmit={second} className="stack">
            <p style={{ margin: 0 }}>First sign-in: set up two-step sign-in. Scan this with Google Authenticator or Microsoft Authenticator.</p>
            <div className="row">
              <span className="qr"><img alt="QR code for your authenticator app" src={qr(step.totpUri!)} /></span>
              <div className="small"><div className="muted">Or type this key:</div><code style={{ overflowWrap: 'anywhere' }}>{step.totpSecret!.match(/.{1,4}/g)!.join(' ')}</code></div>
            </div>
            {step.mustChangePassword && (
              <div><label htmlFor="np">New password</label><input id="np" type="password" autoComplete="new-password" value={newPassword} onChange={e => setNewPassword(e.target.value)} required minLength={12} />
                <p className="help">At least 12 characters. Replaces the temporary password you were given.</p></div>
            )}
            <div><label htmlFor="code">6-digit code shown in the app</label>
              <input id="code" inputMode="numeric" autoComplete="one-time-code" pattern="\d{6}" maxLength={6} value={code} onChange={e => setCode(e.target.value.replace(/\D/g, ''))} required /></div>
            <button className="primary" disabled={busy}>Finish set-up</button>
          </form>
        )}

        {demo && !step && (
          <div className="demo zone">
            <b>Demo accounts</b> · password <code>{demo.password}</code> · authenticator code <code>{demo.code}</code>
            <div>{demo.accounts.map(a => (
              <button key={a.email} type="button" onClick={() => { setEmail(a.email); setPassword(demo.password) }}>{a.name} · {a.role.toLowerCase()}</button>
            ))}</div>
          </div>
        )}
      </div>
    </div>
  )
}
