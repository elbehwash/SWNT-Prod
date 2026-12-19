import { useState, type FormEvent } from 'react'
import { get, post } from './api'
import { can, type AuditEntry, type Change, type ChainCheck, type Role, type StaffUser, type Summary, type Verification } from './types'
import { Copy, EnvBadge, Loading, Modal, Pill, egp, label, pct, useAction, useLoad, useMe, when, whenFull } from './ui'

// ------------------------------------------------------------------ home

export function Home({ list, error, open, pending, openApprovals }: { list: Summary[] | null; error: string | null; open: (k: string) => void; pending: number; openApprovals: () => void }) {
  if (!list) return <Loading error={error} />
  const down = list.filter(i => i.enabled && (i.health.level === 'DOWN' || i.health.level === 'DEGRADED'))
  return (
    <>
      <div className="page-head"><div><h1>Integrations</h1><p>Every outside system SWNTQ talks to. Open one to change its settings and keys, test it, or read its calls.</p></div></div>
      {down.length > 0 && <div className="banner err">{down.map(d => d.name).join(', ')} not answering normally.</div>}
      {pending > 0 && <div className="banner live row">{pending} change{pending > 1 ? 's' : ''} waiting for a second admin. <button className="link" onClick={openApprovals}>Review</button></div>}
      <div className="grid">
        {list.map(i => (
          <button key={i.key} className="card stack" style={{ textAlign: 'start', fontWeight: 400, height: 'auto', padding: 16 }} onClick={() => open(i.key)}>
            <div className="row"><h2>{i.name}</h2><span style={{ marginInlineStart: 'auto' }}><EnvBadge env={i.activeEnv} /></span></div>
            <div className="row"><Pill v={i.health.level} /><span className="small muted">{label(i.category)}</span></div>
            <div className="small">{i.health.detail}</div>
            {i.stats24h && <div className="small muted">{i.stats24h.calls.toLocaleString('en')} calls in 24 h · {pct(i.stats24h.success, i.stats24h.calls)} succeeded · 95% within {i.stats24h.p95Ms ?? '—'} ms</div>}
            {i.status && <div className="small muted">{i.status}</div>}
            {i.pendingChanges > 0 && <div className="small"><Pill v="PENDING" text={i.pendingChanges + ' waiting for approval'} /></div>}
          </button>
        ))}
      </div>
      <p className="small muted" style={{ marginTop: 24, maxWidth: '75ch' }}>A new integration appears here by itself once its adapter is added to the backend: it describes its settings and keys, and this console builds the forms, approvals and logs from that.</p>
    </>
  )
}

// ------------------------------------------------------------------ approvals

export function Approvals({ onChanged }: { onChanged: () => void }) {
  const me = useMe()
  const [show, setShow] = useState<'PENDING' | ''>('PENDING')
  const { data, error, reload } = useLoad(() => get<Change[]>('/v1/admin/changes' + (show ? '?status=' + show : '')), [show])
  const [reject, setReject] = useState<Change | null>(null)
  const [note, setNote] = useState('')
  const { busy, run } = useAction()
  const done = (ok: boolean) => { if (ok) { reload(); onChanged() } }
  const doReject = (e: FormEvent) => { e.preventDefault(); run(() => post(`/v1/admin/changes/${reject!.id}/reject`, { note }), 'Rejected').then(ok => { if (ok) { setReject(null); setNote('') } done(ok) }) }
  return (
    <>
      <div className="page-head"><div><h1>Approvals</h1><p>Changes to live settings and keys, switching an integration on in live, and choosing sandbox or live all need a second admin. A proposal expires after 24 hours.</p></div></div>
      <div className="seg" role="group" aria-label="Show" style={{ marginBottom: 14 }}>
        <button aria-pressed={show === 'PENDING'} onClick={() => setShow('PENDING')}>Waiting</button><button aria-pressed={show === ''} onClick={() => setShow('')}>All</button>
      </div>
      {!data ? <Loading error={error} /> : data.length === 0 ? <p className="muted">Nothing is waiting.</p> : (
        <div className="stack">
          {data.map(c => {
            const mine = c.proposedBy === me?.email
            return (
              <section key={c.id} className="card stack">
                <div className="row"><h2>{c.integrationName}: {c.summary}</h2><span style={{ marginInlineStart: 'auto' }} className="row"><EnvBadge env={c.env} /><Pill v={c.status} /></span></div>
                <div className="small muted">Proposed by {c.proposedBy} · {when(c.proposedAt)}{c.status === 'PENDING' ? ' · expires ' + when(c.expiresAt) : ''}{c.decidedBy ? ` · ${label(c.status).toLowerCase()} by ${c.decidedBy} ${when(c.decidedAt)}` : ''}</div>
                {c.reason && <div><b>Reason:</b> {c.reason}</div>}
                <div className="scroll"><table className="diff">
                  <thead><tr><th>What</th><th>Field</th><th>Now</th><th>After</th></tr></thead>
                  <tbody>{c.diff.map(d => <tr key={d.field}><td>{d.label}</td><td><code>{d.field}</code></td><td>{d.before ?? '(empty)'}</td><td>{d.after ?? '(empty)'}</td></tr>)}</tbody>
                </table></div>
                {c.decisionNote && <div className="small"><b>Note:</b> {c.decisionNote}</div>}
                {c.status === 'PENDING' && (
                  <div className="row">
                    {mine
                      ? <><span className="small muted">You proposed this, so another admin must approve it.</span><button disabled={busy} onClick={() => run(() => post(`/v1/admin/changes/${c.id}/cancel`), 'Cancelled').then(done)}>Cancel it</button></>
                      : can(me, 'ADMIN')
                        ? <><button className="primary" disabled={busy} onClick={() => run(() => post(`/v1/admin/changes/${c.id}/approve`, {}), 'Approved and applied').then(done)}>Approve and apply</button><button disabled={busy} onClick={() => setReject(c)}>Reject…</button></>
                        : <span className="small muted">Only admins decide.</span>}
                  </div>
                )}
              </section>
            )
          })}
        </div>
      )}
      <Modal open={!!reject} title="Reject this change" onClose={() => setReject(null)}>
        <form onSubmit={doReject} className="stack">
          <div><label htmlFor="rn">Why</label><textarea id="rn" value={note} onChange={e => setNote(e.target.value)} required /></div>
          <div className="row"><button className="danger" disabled={busy}>Reject</button><button type="button" onClick={() => setReject(null)}>Back</button></div>
        </form>
      </Modal>
    </>
  )
}

// ------------------------------------------------------------------ audit

export function Audit() {
  const [target, setTarget] = useState('')
  const { data, error } = useLoad(() => get<AuditEntry[]>('/v1/admin/audit?limit=200' + (target ? '&target=' + encodeURIComponent(target) : '')), [target])
  const [check, setCheck] = useState<ChainCheck | null>(null)
  const { busy, run } = useAction()
  return (
    <>
      <div className="page-head"><div><h1>Audit log</h1><p>Every sign-in and every action in this console, in order. Entries cannot be edited or deleted, and each one is chained to the one before, so tampering shows.</p></div></div>
      <div className="row" style={{ marginBottom: 14 }}>
        <div style={{ width: 260 }}><label htmlFor="tg">Show</label>
          <select id="tg" value={target} onChange={e => setTarget(e.target.value)}>
            <option value="">Everything</option><option value="integration:">Integrations</option><option value="console-user:">Staff and sign-ins</option>
            <option value="settlement">Settlement</option><option value="fee:">Fees</option><option value="treasury">Prefund</option>
          </select></div>
        <button style={{ alignSelf: 'end' }} disabled={busy} onClick={() => run(async () => setCheck(await get<ChainCheck>('/v1/admin/audit/verify')))}>Check the chain</button>
      </div>
      {check && <div className={'banner ' + (check.ok ? 'ok' : 'err')}>{check.ok ? 'Intact: ' : 'Broken: '}{check.detail}</div>}
      {!data ? <Loading error={error} /> : (
        <div className="scroll"><table>
          <thead><tr><th className="num">#</th><th>Time</th><th>Who</th><th>What</th><th>On</th><th>Details</th></tr></thead>
          <tbody>{data.map(e => (
            <tr key={e.seq}><td className="num muted">{e.seq}</td><td style={{ whiteSpace: 'nowrap' }} title={whenFull(e.at)}>{when(e.at)}</td>
              <td className="small">{e.actorEmail ?? 'system'}{e.ip && <div className="muted">{e.ip}</div>}</td><td>{label(e.action)}</td><td><code>{e.target}</code></td>
              <td className="small">{Object.entries(e.detail).filter(([, v]) => v != null && v !== '').map(([k, v]) => <div key={k}><span className="muted">{k}:</span> {typeof v === 'object' ? JSON.stringify(v) : String(v)}</div>)}</td></tr>
          ))}</tbody>
        </table></div>
      )}
    </>
  )
}

// ------------------------------------------------------------------ staff

const ROLES: [Role, string][] = [['VIEWER', 'Viewer: reads everything'], ['OPERATOR', 'Operator: also tests connections, closes settlement differences, records prefunding'], ['ADMIN', 'Admin: also changes settings, keys, fees and staff; approves changes']]

export function Staff() {
  const me = useMe()
  const { data, error, reload } = useLoad(() => get<StaffUser[]>('/v1/admin/console-users'), [])
  const [adding, setAdding] = useState(false)
  const [form, setForm] = useState({ email: '', displayName: '', role: 'VIEWER' as Role })
  const [temp, setTemp] = useState<{ email: string; password: string } | null>(null)
  const { busy, run } = useAction()
  const admin = can(me, 'ADMIN')
  const add = (e: FormEvent) => {
    e.preventDefault()
    run(async () => { const r = await post<{ user: StaffUser; temporaryPassword: string }>('/v1/admin/console-users', form); setTemp({ email: r.user.email, password: r.temporaryPassword }) })
      .then(ok => { if (ok) { setAdding(false); setForm({ email: '', displayName: '', role: 'VIEWER' }); reload() } })
  }
  const act = (u: StaffUser, path: string, body: unknown, msg: string) => run(async () => {
    const r = await post<{ temporaryPassword?: string } | null>(`/v1/admin/console-users/${u.id}/${path}`, body)
    if (r?.temporaryPassword) setTemp({ email: u.email, password: r.temporaryPassword })
  }, msg).then(ok => ok && reload())
  return (
    <>
      <div className="page-head"><div><h1>Staff</h1><p>People who can sign in to this console. Each signs in with a password and an authenticator app.</p></div>
        {admin && <button className="primary" style={{ marginInlineStart: 'auto' }} onClick={() => setAdding(true)}>Add a person</button>}</div>
      <ul className="small muted" style={{ marginTop: 0 }}>{ROLES.map(([r, t]) => <li key={r}>{t}</li>)}</ul>
      {!data ? <Loading error={error} /> : (
        <div className="scroll"><table>
          <thead><tr><th>Person</th><th>Role</th><th>Authenticator</th><th>Last sign-in</th><th></th></tr></thead>
          <tbody>{data.map(u => (
            <tr key={u.id} style={{ opacity: u.active ? 1 : 0.55 }}>
              <td>{u.displayName}<div className="small muted">{u.email}{!u.active && ' · disabled'}{u.lockedUntil && Date.parse(u.lockedUntil) > Date.now() && ' · locked until ' + when(u.lockedUntil)}</div></td>
              <td>{admin && u.id !== me?.id
                ? <select aria-label={'Role of ' + u.email} value={u.role} disabled={busy} onChange={e => act(u, 'role', { role: e.target.value }, 'Role changed; their sessions ended')} style={{ width: 'auto' }}>{ROLES.map(([r]) => <option key={r} value={r}>{label(r)}</option>)}</select>
                : label(u.role)}</td>
              <td>{u.mfaEnrolled ? <Pill v="OK" text="Set up" /> : <Pill v="PENDING" text="At first sign-in" />}</td>
              <td style={{ whiteSpace: 'nowrap' }}>{when(u.lastLoginAt)}</td>
              <td>{admin && u.id !== me?.id && (
                <div className="row">
                  <button className="link" disabled={busy} onClick={() => act(u, u.active ? 'disable' : 'enable', {}, u.active ? 'Disabled; sessions ended' : 'Enabled')}>{u.active ? 'Disable' : 'Enable'}</button>
                  <button className="link" disabled={busy} onClick={() => act(u, 'reset-mfa', {}, 'Authenticator reset')}>Lost phone</button>
                </div>
              )}</td>
            </tr>
          ))}</tbody>
        </table></div>
      )}
      <Modal open={adding} title="Add a person" onClose={() => setAdding(false)}>
        <form onSubmit={add} className="stack">
          <div><label htmlFor="ne">Work email</label><input id="ne" type="email" value={form.email} onChange={e => setForm({ ...form, email: e.target.value })} required /></div>
          <div><label htmlFor="nn">Name</label><input id="nn" value={form.displayName} onChange={e => setForm({ ...form, displayName: e.target.value })} required /></div>
          <div><label htmlFor="nr">Role</label><select id="nr" value={form.role} onChange={e => setForm({ ...form, role: e.target.value as Role })}>{ROLES.map(([r, t]) => <option key={r} value={r}>{t}</option>)}</select></div>
          <div className="row"><button className="primary" disabled={busy}>Add</button><button type="button" onClick={() => setAdding(false)}>Cancel</button></div>
        </form>
      </Modal>
      <Modal open={!!temp} title="One-time password" onClose={() => setTemp(null)}>
        <p style={{ margin: 0 }}>Give this to {temp?.email} in person or by phone, not by email. It works once: at first sign-in they choose their own password and set up their authenticator app. It will not be shown again.</p>
        <pre>{temp?.password}</pre>
        <div className="row">{temp && <Copy text={temp.password} />}<button onClick={() => setTemp(null)}>Done</button></div>
      </Modal>
    </>
  )
}

// ------------------------------------------------------------------ business verification (KYB)

export function Verifications() {
  const me = useMe()
  const [status, setStatus] = useState('SUBMITTED')
  const list = useLoad(() => get<Verification[]>('/v1/admin/merchant-verifications' + (status ? '?status=' + status : '')), [status])
  const [open, setOpen] = useState<Verification | null>(null)
  const [decision, setDecision] = useState('APPROVED')
  const [note, setNote] = useState('')
  const { busy, run } = useAction()

  const decide = (e: FormEvent) => {
    e.preventDefault()
    run(() => post(`/v1/admin/merchant-verifications/${open!.merchantId}/review`, { decision, note: note || null }), decision === 'APPROVED' ? 'Business verified' : 'Sent back to the business')
      .then(ok => { if (ok) { setOpen(null); setNote(''); list.reload() } })
  }

  return (
    <>
      <div className="page-head"><div><h1>Business verification</h1><p>Check each business's details against its commercial register extract, tax card and the owner's national ID before approving. Until approved, a business takes at most EGP 20,000 a month.</p></div></div>
      <div className="seg" role="group" aria-label="Show" style={{ marginBottom: 14 }}>
        {[['SUBMITTED', 'Waiting'], ['REJECTED', 'Sent back'], ['APPROVED', 'Verified'], ['', 'All']].map(([v, t]) => <button key={v} aria-pressed={status === v} onClick={() => setStatus(v)}>{t}</button>)}
      </div>
      {!list.data ? <Loading error={list.error} /> : list.data.length === 0 ? <p className="muted">Nothing here.</p> : (
        <div className="scroll"><table>
          <thead><tr><th>Business</th><th>Legal details</th><th>Owner</th><th className="num">This month</th><th>Sent</th><th>Status</th><th></th></tr></thead>
          <tbody>{list.data.map(v => (
            <tr key={v.merchantId}><td><b>{v.merchantName}</b><div className="small muted">{v.governorate}</div></td>
              <td className="small">{v.legalName}<div className="muted">CR {v.commercialRegNo} · Tax {v.taxRegNo}</div></td>
              <td className="small">{v.ownerName}<div className="muted">ID ****{v.ownerNationalIdLast4}</div></td>
              <td className="num">{egp(v.monthVolume)}{v.monthlyCap != null && <div className="small muted">of {egp(v.monthlyCap)}</div>}</td>
              <td style={{ whiteSpace: 'nowrap' }}>{v.submittedAt ? when(v.submittedAt) : '—'}</td>
              <td><Pill v={v.status} />{v.reviewNote && <div className="small muted">{v.reviewNote}</div>}</td>
              <td>{can(me, 'OPERATOR') && v.status === 'SUBMITTED' && <button onClick={() => { setOpen(v); setDecision('APPROVED') }}>Review…</button>}</td></tr>
          ))}</tbody>
        </table></div>
      )}
      <Modal open={!!open} title={open ? 'Review ' + (open.merchantName ?? '') : ''} onClose={() => setOpen(null)}>
        <form onSubmit={decide} className="stack">
          <p className="small" style={{ margin: 0 }}>{open?.legalName} · commercial register {open?.commercialRegNo} · tax registration {open?.taxRegNo}<br />{open?.address}, {open?.governorate}</p>
          <div className="seg" role="group" aria-label="Decision">{['APPROVED', 'REJECTED'].map(o => <button type="button" key={o} aria-pressed={decision === o} onClick={() => setDecision(o)}>{o === 'APPROVED' ? 'Approve' : 'Send back'}</button>)}</div>
          <div><label htmlFor="vn">{decision === 'APPROVED' ? 'What you checked' : 'What the business must fix'}</label>
            <textarea id="vn" value={note} onChange={e => setNote(e.target.value)} required={decision === 'REJECTED'} maxLength={300} placeholder={decision === 'APPROVED' ? 'e.g. CR extract and tax card match' : 'e.g. The tax number does not match the tax card'} /></div>
          <div className="row"><button className="primary" disabled={busy}>{decision === 'APPROVED' ? 'Approve' : 'Send back'}</button><button type="button" onClick={() => setOpen(null)}>Cancel</button></div>
        </form>
      </Modal>
    </>
  )
}
