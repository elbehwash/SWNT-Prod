import { useState, type FormEvent } from 'react'
import { get, post } from './api'
import { can, type Call, type ChangeOutcome, type Detail, type Env, type FeeRule, type FieldSpec, type Prefund, type ReconException, type Report, type TestResult } from './types'
import { Copy, EnvBadge, Json, Loading, Modal, Pill, businessDay, egp, label, pct, useAction, useLoad, useMe, useToast, when, whenFull } from './ui'

type Tab = 'overview' | 'settings' | 'keys' | 'calls' | 'fees' | 'settlement' | 'prefund'

export default function Integration({ k, onChanged }: { k: string; onChanged: () => void }) {
  const { data, error, reload } = useLoad(() => get<Detail>('/v1/admin/integrations/' + k), [k])
  const [tab, setTab] = useState<Tab>('overview')
  if (!data) return <Loading error={error} />
  const s = data.summary
  const caps = new Set(s.capabilities)
  const tabs: [Tab, string, boolean][] = [
    ['overview', 'Overview', true], ['settings', 'Settings', true], ['keys', 'Keys', true], ['calls', 'Call log', caps.has('CALL_LOG')],
    ['fees', 'Fees', caps.has('FEES')], ['settlement', 'Settlement', caps.has('SETTLEMENT')], ['prefund', 'Prefund', caps.has('PREFUND')],
  ]
  const refresh = () => { reload(); onChanged() }
  return (
    <>
      <div className="page-head">
        <div>
          <h1>{s.name}</h1>
          <p>{s.description}</p>
        </div>
        <div className="row" style={{ marginInlineStart: 'auto' }}>
          <EnvBadge env={s.activeEnv} /><Pill v={s.health.level} />
        </div>
      </div>
      {s.status && <div className="banner">{s.status}</div>}
      <div className="tabs" role="tablist">
        {tabs.filter(t => t[2]).map(([id, name]) => (
          <button key={id} role="tab" aria-selected={tab === id} onClick={() => setTab(id)}>
            {name}{id === 'overview' && s.pendingChanges > 0 ? ` (${s.pendingChanges} waiting)` : ''}
          </button>
        ))}
      </div>
      {tab === 'overview' && <Overview d={data} refresh={refresh} />}
      {tab === 'settings' && <Settings d={data} refresh={refresh} />}
      {tab === 'keys' && <Keys d={data} refresh={refresh} />}
      {tab === 'calls' && <Calls k={k} />}
      {tab === 'fees' && <Fees />}
      {tab === 'settlement' && <Settlement />}
      {tab === 'prefund' && <PrefundView />}
    </>
  )
}

function outcomeText(o: ChangeOutcome) {
  return o.status === 'APPLIED' ? o.change.summary + ': done' : o.change.summary + ': sent to a second admin for approval'
}

// ------------------------------------------------------------------ overview

function Overview({ d, refresh }: { d: Detail; refresh: () => void }) {
  const me = useMe()
  const s = d.summary
  const { busy, run } = useAction()
  const toast = useToast()
  const [ask, setAsk] = useState<null | { title: string; body: string; path: string; payload: Record<string, unknown>; needsReason: boolean; danger?: boolean }>(null)
  const [reason, setReason] = useState('')
  const [testEnv, setTestEnv] = useState<Env>(s.activeEnv)
  const [test, setTest] = useState<TestResult | null>(null)
  const st = s.stats24h
  const other: Env = s.activeEnv === 'LIVE' ? 'SANDBOX' : 'LIVE'

  const confirm = async (e: FormEvent) => {
    e.preventDefault()
    let out: ChangeOutcome | null = null
    if (await run(async () => { out = await post<ChangeOutcome>(ask!.path, { ...ask!.payload, reason }) })) {
      toast({ text: outcomeText(out!) }); setAsk(null); setReason(''); refresh()
    }
  }
  const runTest = () => run(async () => setTest(await post<TestResult>(`/v1/admin/integrations/${s.key}/test?env=${testEnv}`, {})))

  return (
    <div className="stack">
      <div className="grid">
        <section className="card stack">
          <h2>Status</h2>
          <div className="row"><Pill v={s.health.level} /><span>{s.health.detail}</span></div>
          <div className="row">
            <span>Payments {s.enabled ? 'flow through' : 'are stopped for'} {s.name}, using <EnvBadge env={s.activeEnv} />.</span>
          </div>
          {can(me, 'ADMIN') && (
            <div className="row">
              {s.enabled
                ? <button className="danger" onClick={() => setAsk({ title: 'Switch off ' + s.name + '?', body: 'Every call stops at once, both ways: in-app payments, payouts and post-office top-ups are refused until it is switched on again. Use this in an incident. It does not wait for a second admin.', path: `/v1/admin/integrations/${s.key}/enabled`, payload: { enabled: false }, needsReason: false, danger: true })}>Switch off</button>
                : <button className="primary" onClick={() => setAsk({ title: 'Switch on ' + s.name + '?', body: s.activeEnv === 'LIVE' ? 'It is set to live, so a second admin must approve.' : 'Calls resume at once.', path: `/v1/admin/integrations/${s.key}/enabled`, payload: { enabled: true }, needsReason: s.activeEnv === 'LIVE' })}>Switch on</button>}
              <button onClick={() => setAsk({ title: 'Use ' + other.toLowerCase() + '?', body: other === 'LIVE' ? 'Real money will move through ' + s.name + "'s production system. A second admin must approve." : 'Payments will go to the sandbox, not to production. A second admin must approve.', path: `/v1/admin/integrations/${s.key}/active-env`, payload: { env: other }, needsReason: true })}>
                Use {other === 'LIVE' ? 'live' : 'sandbox'}…
              </button>
            </div>
          )}
        </section>

        <section className="card stack">
          <h2>Test the connection</h2>
          <p className="muted small" style={{ margin: 0 }}>Checks the keys and calls the partner's health endpoint. Moves no money.</p>
          <div className="row">
            <div className="seg" role="group" aria-label="Environment to test">
              {(['SANDBOX', 'LIVE'] as Env[]).map(e => <button key={e} aria-pressed={testEnv === e} onClick={() => { setTestEnv(e); setTest(null) }}>{e === 'LIVE' ? 'Live' : 'Sandbox'}</button>)}
            </div>
            <button className="primary" disabled={busy || !can(me, 'OPERATOR')} onClick={runTest}>Run test</button>
          </div>
          {test && (
            <ul className="steps" style={{ margin: 0, paddingInlineStart: 18 }}>
              {test.steps.map(x => <li key={x.name}><b className={x.ok ? 'ok' : 'no'}>{x.ok ? 'Passed' : 'Failed'}</b> · {x.name}: {x.detail}{x.ms != null ? ` (${x.ms} ms)` : ''}</li>)}
            </ul>
          )}
        </section>
      </div>

      {st && (
        <section>
          <h2>Last 24 hours</h2>
          <div className="tiles">
            <div className="tile"><b>{st.calls.toLocaleString('en')}</b><span>calls</span></div>
            <div className="tile"><b>{pct(st.success, st.calls)}</b><span>succeeded</span></div>
            <div className="tile"><b>{st.declined}</b><span>declined (business)</span></div>
            <div className="tile"><b style={{ color: st.unavailable ? 'var(--bad)' : undefined }}>{st.unavailable}</b><span>no answer or error</span></div>
            <div className="tile"><b>{st.p95Ms ?? '—'}<small style={{ fontSize: 14 }}> ms</small></b><span>95% answered within</span></div>
          </div>
        </section>
      )}
      {d.docs && <p className="small muted">Interface: {d.docs.startsWith('http') ? <a href={d.docs} target="_blank" rel="noreferrer">{d.docs}</a> : <code>{d.docs}</code>}</p>}

      <Modal open={!!ask} title={ask?.title ?? ''} onClose={() => setAsk(null)}>
        <form onSubmit={confirm} className="stack">
          <p style={{ margin: 0 }}>{ask?.body}</p>
          <div><label htmlFor="why">Reason{ask?.needsReason ? '' : ' (optional)'}</label>
            <textarea id="why" value={reason} onChange={e => setReason(e.target.value)} required={ask?.needsReason} placeholder="For the approver and the audit log" /></div>
          <div className="row"><button className={ask?.danger ? 'danger' : 'primary'} disabled={busy}>{ask?.needsReason ? 'Send for approval' : 'Confirm'}</button><button type="button" onClick={() => setAsk(null)}>Cancel</button></div>
        </form>
      </Modal>
    </div>
  )
}

// ------------------------------------------------------------------ settings

function Settings({ d, refresh }: { d: Detail; refresh: () => void }) {
  const me = useMe()
  const [env, setEnv] = useState<Env>(d.summary.activeEnv)
  const cfg = d.environments.find(e => e.env === env)!
  const fields = d.fields.filter(f => f.type !== 'SECRET')
  const [values, setValues] = useState<Record<string, string>>({})
  const [reason, setReason] = useState('')
  const { busy, run } = useAction()
  const toast = useToast()
  const current = (f: FieldSpec) => values[env + f.name] ?? cfg.settings[f.name] ?? ''
  const changed = fields.filter(f => current(f) !== (cfg.settings[f.name] ?? ''))
  const editable = can(me, 'ADMIN')

  const save = async (e: FormEvent) => {
    e.preventDefault()
    let out: ChangeOutcome | null = null
    const ok = await run(async () => { out = await post<ChangeOutcome>(`/v1/admin/integrations/${d.summary.key}/settings/${env}`, { settings: Object.fromEntries(changed.map(f => [f.name, current(f)])), reason }) })
    if (ok) { toast({ text: outcomeText(out!) }); setValues({}); setReason(''); refresh() }
  }

  return (
    <form onSubmit={save} className="stack" style={{ maxWidth: 760 }}>
      <EnvPicker env={env} setEnv={setEnv} active={d.summary.activeEnv} />
      {env === 'LIVE' && <div className="banner live">Live settings change what happens to real money. Saving sends the change to a second admin, who must approve it within 24 hours.</div>}
      {!editable && <div className="banner">You can see settings. Changing them needs the admin role.</div>}
      {fields.map(f => (
        <div key={f.name}>
          <label htmlFor={'f-' + f.name}>{f.label}{f.required || (env === 'LIVE' && f.requiredInLive) ? '' : ' (optional)'}</label>
          {f.type === 'BOOLEAN' || f.type === 'CHOICE'
            ? <select id={'f-' + f.name} value={current(f)} disabled={!editable} onChange={e => setValues({ ...values, [env + f.name]: e.target.value })}>
                <option value="">—</option>{(f.type === 'BOOLEAN' ? ['true', 'false'] : f.choices).map(c => <option key={c}>{c}</option>)}
              </select>
            : <input id={'f-' + f.name} type={f.type === 'NUMBER' ? 'number' : f.type === 'URL' ? 'url' : 'text'} min={f.min ?? undefined} max={f.max ?? undefined}
                value={current(f)} disabled={!editable} spellCheck={false} onChange={e => setValues({ ...values, [env + f.name]: e.target.value })} />}
          {f.help && <p className="help">{f.help}</p>}
        </div>
      ))}
      {editable && (
        <>
          <div><label htmlFor="reason">Reason{env === 'LIVE' ? '' : ' (optional)'}</label><textarea id="reason" value={reason} onChange={e => setReason(e.target.value)} required={env === 'LIVE'} /></div>
          <div className="row">
            <button className="primary" disabled={busy || changed.length === 0}>{env === 'LIVE' ? 'Send for approval' : 'Save'}</button>
            {changed.length > 0 && <span className="muted small">{changed.length} changed</span>}
          </div>
        </>
      )}
    </form>
  )
}

function EnvPicker({ env, setEnv, active }: { env: Env; setEnv: (e: Env) => void; active: Env }) {
  return (
    <div className="row">
      <div className="seg" role="group" aria-label="Environment">
        {(['SANDBOX', 'LIVE'] as Env[]).map(e => <button type="button" key={e} aria-pressed={env === e} onClick={() => setEnv(e)}>{e === 'LIVE' ? 'Live' : 'Sandbox'}{e === active ? ' · in use' : ''}</button>)}
      </div>
    </div>
  )
}

// ------------------------------------------------------------------ keys

function Keys({ d, refresh }: { d: Detail; refresh: () => void }) {
  const me = useMe()
  const [env, setEnv] = useState<Env>(d.summary.activeEnv)
  const cfg = d.environments.find(e => e.env === env)!
  const [edit, setEdit] = useState<string | null>(null)
  const [value, setValue] = useState('')
  const [reason, setReason] = useState('')
  const { busy, run } = useAction()
  const toast = useToast()
  const field = (n: string) => d.fields.find(f => f.name === n)!

  const save = async (e: FormEvent) => {
    e.preventDefault()
    let out: ChangeOutcome | null = null
    if (await run(async () => { out = await post<ChangeOutcome>(`/v1/admin/integrations/${d.summary.key}/secrets/${env}/${edit}`, { value, reason }) })) {
      toast({ text: outcomeText(out!) }); setEdit(null); setValue(''); setReason(''); refresh()
    }
  }

  return (
    <div className="stack" style={{ maxWidth: 820 }}>
      <EnvPicker env={env} setEnv={setEnv} active={d.summary.activeEnv} />
      <p className="muted small" style={{ margin: 0 }}>Keys are encrypted on the server and never shown again, to anyone. The fingerprint lets you check a key against the partner's copy without revealing it.</p>
      {cfg.secrets.map(s => (
        <section key={s.name} className="card stack">
          <div className="row"><h3>{s.label}</h3><span style={{ marginInlineStart: 'auto' }}><Pill v={s.set ? 'OK' : 'NOT_CONFIGURED'} text={s.set ? 'Set' : 'Not set'} /></span></div>
          {field(s.name).help && <p className="help" style={{ margin: 0 }}>{field(s.name).help}</p>}
          {s.set && <div className="small">Fingerprint <code>{s.fingerprint}</code> · set {when(s.setAt)} by {s.setBy}</div>}
          {s.previousFingerprint && (
            <div className="banner small" style={{ margin: 0 }}>
              Previous key <code>{s.previousFingerprint}</code> still accepted until {whenFull(s.previousValidUntil)}, so the partner can switch over.
              {can(me, 'ADMIN') && <> <button className="link" disabled={busy} onClick={() => run(() => post(`/v1/admin/integrations/${d.summary.key}/secrets/${env}/${s.name}/retire-previous`), 'Previous key retired').then(ok => ok && refresh())}>Retire it now</button></>}
            </div>
          )}
          {can(me, 'ADMIN') && <div><button onClick={() => { setEdit(s.name); setValue(''); setReason('') }}>{s.set ? 'Rotate' : 'Set'} key</button></div>}
        </section>
      ))}
      <Modal open={!!edit} title={(edit && cfg.secrets.find(s => s.name === edit)?.set ? 'Rotate ' : 'Set ') + (edit ? field(edit).label : '')} onClose={() => setEdit(null)}>
        <form onSubmit={save} className="stack">
          {env === 'LIVE' && <div className="banner live" style={{ margin: 0 }}>Live key: a second admin must approve before it is used.</div>}
          <div><label htmlFor="secret">New value ({env === 'LIVE' ? 'live' : 'sandbox'})</label>
            <input id="secret" type="password" autoComplete="off" spellCheck={false} value={value} onChange={e => setValue(e.target.value)} required minLength={edit ? field(edit).minLength : 0} />
            <p className="help">Paste it from the partner's secure channel. At least {edit ? field(edit).minLength : 0} characters.</p></div>
          <div><label htmlFor="sreason">Reason{env === 'LIVE' ? '' : ' (optional)'}</label><textarea id="sreason" value={reason} onChange={e => setReason(e.target.value)} required={env === 'LIVE'} /></div>
          <div className="row"><button className="primary" disabled={busy}>{env === 'LIVE' ? 'Send for approval' : 'Save key'}</button><button type="button" onClick={() => setEdit(null)}>Cancel</button></div>
        </form>
      </Modal>
    </div>
  )
}

// ------------------------------------------------------------------ call log

const OPS = ['DEBIT_CUSTOMER', 'TRANSFER', 'LINK_ACCOUNT', 'MANDATE_STATUS', 'BALANCE_INQUIRY', 'SWNTQ_BALANCE', 'SETTLEMENT_REPORT', 'STATEMENT']

function Calls({ k }: { k: string }) {
  const [status, setStatus] = useState('')
  const [op, setOp] = useState('')
  const [more, setMore] = useState<Call[]>([])
  const [open, setOpen] = useState<string | null>(null)
  const q = (before?: string) => `/v1/admin/integrations/${k}/calls?limit=50${status ? '&status=' + status : ''}${op ? '&operation=' + op : ''}${before ? '&before=' + encodeURIComponent(before) : ''}`
  const { data, error } = useLoad(() => { setMore([]); return get<Call[]>(q()) }, [k, status, op])
  const rows = [...(data ?? []), ...more]
  const loadMore = async () => { const last = rows[rows.length - 1]; if (last) setMore([...more, ...(await get<Call[]>(q(last.at)))]) }
  return (
    <div className="stack">
      <div className="row">
        <div style={{ width: 200 }}><label htmlFor="st">Result</label><select id="st" value={status} onChange={e => setStatus(e.target.value)}><option value="">All</option>{['SUCCESS', 'DECLINED', 'UNAVAILABLE'].map(s => <option key={s} value={s}>{label(s)}</option>)}</select></div>
        <div style={{ width: 240 }}><label htmlFor="op">Operation</label><select id="op" value={op} onChange={e => setOp(e.target.value)}><option value="">All</option>{OPS.map(s => <option key={s} value={s}>{label(s)}</option>)}</select></div>
      </div>
      <p className="muted small" style={{ margin: 0 }}>National IDs, account and phone numbers and keys are masked before they reach this page. Select a row to see the request and answer.</p>
      {!data ? <Loading error={error} /> : (
        <div className="scroll">
          <table>
            <thead><tr><th>Time</th><th>Operation</th><th>Result</th><th className="num">Amount</th><th className="num">ms</th><th>Reference</th></tr></thead>
            <tbody>
              {rows.map(c => (
                <CallRow key={c.id} c={c} open={open === c.id} toggle={() => setOpen(open === c.id ? null : c.id)} />
              ))}
            </tbody>
          </table>
          {rows.length === 0 && <p className="muted">No calls match.</p>}
          {rows.length >= 50 && <button onClick={loadMore} style={{ marginTop: 10 }}>Load older</button>}
        </div>
      )}
    </div>
  )
}

function CallRow({ c, open, toggle }: { c: Call; open: boolean; toggle: () => void }) {
  return (
    <>
      <tr className="click" onClick={toggle} tabIndex={0} onKeyDown={e => (e.key === 'Enter' || e.key === ' ') && (e.preventDefault(), toggle())} aria-expanded={open}>
        <td style={{ whiteSpace: 'nowrap' }}>{when(c.at)}</td><td>{label(c.operation)}</td><td><Pill v={c.status} /></td>
        <td className="num">{c.amount != null ? egp(c.amount) : ''}</td><td className="num">{c.durationMs ?? ''}</td><td><code>{c.externalRef ?? ''}</code></td>
      </tr>
      {open && (
        <tr><td colSpan={6}>
          <div className="grid">
            <div><div className="small muted">Request · key <code>{c.idempotencyKey}</code></div><Json value={c.request} /></div>
            <div><div className="small muted">Answer</div><Json value={c.response} /></div>
          </div>
        </td></tr>
      )}
    </>
  )
}

// ------------------------------------------------------------------ fees

const FEE_NAMES: Record<string, string> = {
  MERCHANT_FEE: 'SWNTQ fee charged to merchants', EGYPT_POST_FEE_SHARE: "Egypt Post's share of the SWNTQ fee",
  EGYPT_POST_IN_APP_DEBIT: 'Egypt Post fee per in-app debit', EGYPT_POST_CASH_COLLECTION: 'Egypt Post fee per cash top-up',
}
/** For the share, only the rate is used: it is a percentage of SWNTQ's fee, not of the sale. */
const isShare = (code: string) => code === 'EGYPT_POST_FEE_SHARE'

function Fees() {
  const me = useMe()
  const { data, error, reload } = useLoad(() => get<FeeRule[]>('/v1/admin/fees'), [])
  const [form, setForm] = useState({ code: 'MERCHANT_FEE', rate: '1', fixed: '0', min: '', max: '', tax: '0', from: '', note: '' })
  const { busy, run } = useAction()
  if (!data) return <Loading error={error} />
  const nowIso = new Date().toISOString()
  const approved = data.filter(r => r.status === 'APPROVED')
  const inForce = (r: FeeRule) => r.status === 'APPROVED' && r.effectiveFrom <= nowIso &&
    !approved.some(o => o.code === r.code && o.effectiveFrom > r.effectiveFrom && o.effectiveFrom <= nowIso)
  const pending = data.filter(r => r.status === 'PENDING')
  const decide = (r: FeeRule, approve: boolean) =>
    run(() => post(`/v1/admin/fees/${r.id}/${approve ? 'approve' : 'reject'}`, {}), approve ? 'Price approved' : 'Price rejected').then(ok => ok && reload())
  const state = (r: FeeRule) =>
    r.status === 'PENDING' ? <Pill v="PENDING" text="Waiting for a second admin" />
      : r.status === 'REJECTED' ? <span className="muted">Rejected</span>
        : inForce(r) ? <Pill v="OK" text="In force" /> : r.effectiveFrom > nowIso ? <Pill v="PENDING" text="Scheduled" /> : <span className="muted">Replaced</span>
  const pound = (s: string) => (s.trim() === '' ? null : Math.round(Number(s) * 100))
  const add = (e: FormEvent) => {
    e.preventDefault()
    run(() => post('/v1/admin/fees', {
      code: form.code, rateBps: Number(form.rate) * 100, fixedAmount: pound(form.fixed) ?? 0, minAmount: pound(form.min), maxAmount: pound(form.max),
      taxBps: Number(form.tax) * 100, effectiveFrom: new Date(form.from).toISOString(), note: form.note || null,
    }), 'Proposed. Another admin must approve it').then(ok => ok && reload())
  }
  const set = (k: keyof typeof form) => (e: { target: { value: string } }) => setForm({ ...form, [k]: e.target.value })
  return (
    <div className="stack">
      <p className="muted" style={{ margin: 0, maxWidth: '75ch' }}>Prices are never edited in place: a new price is a new line with a start date in the future, so every past transaction keeps the price it was charged. One admin proposes a price and a different admin approves it. Egypt Post must give 15 days' notice of a change.</p>
      <FeeExample rules={approved} />
      {pending.length > 0 && (
        <section className="zone stack">
          <h3>Waiting for approval</h3>
          {pending.map(r => (
            <div key={r.id} className="row" style={{ justifyContent: 'space-between', flexWrap: 'wrap', gap: 8 }}>
              <div>
                <b>{FEE_NAMES[r.code] ?? r.code}</b>: {Number(r.rateBps) / 100}%{!isShare(r.code) && <> + {egp(r.fixedAmount)}, min {egp(r.minAmount)}</>} from {when(r.effectiveFrom)}
                {r.note && <div className="small muted">{r.note}</div>}
              </div>
              {can(me, 'ADMIN') && (r.proposedBy === me?.id
                ? <span className="small muted">You proposed this. Another admin must decide.</span>
                : <div className="row" style={{ gap: 8 }}>
                    <button className="primary" disabled={busy} onClick={() => decide(r, true)}>Approve</button>
                    <button disabled={busy} onClick={() => decide(r, false)}>Reject</button>
                  </div>)}
            </div>
          ))}
        </section>
      )}
      <div className="scroll">
        <table>
          <thead><tr><th>Fee</th><th className="num">Rate</th><th className="num">Fixed</th><th className="num">Minimum</th><th className="num">Maximum</th><th className="num">Tax</th><th>From</th><th>Note</th></tr></thead>
          <tbody>{data.map(r => (
            <tr key={r.id} style={{ opacity: inForce(r) || (r.status !== 'REJECTED' && r.effectiveFrom > nowIso) ? 1 : 0.55 }}>
              <td>{FEE_NAMES[r.code] ?? r.code}<div className="small">{state(r)}</div></td>
              <td className="num">{Number(r.rateBps) / 100}%</td><td className="num">{egp(r.fixedAmount)}</td><td className="num">{egp(r.minAmount)}</td><td className="num">{egp(r.maxAmount)}</td>
              <td className="num">{Number(r.taxBps) / 100}%</td><td style={{ whiteSpace: 'nowrap' }}>{when(r.effectiveFrom)}</td><td className="small">{r.note}</td>
            </tr>
          ))}</tbody>
        </table>
      </div>
      {can(me, 'ADMIN') && (
        <form onSubmit={add} className="zone stack" style={{ maxWidth: 760 }}>
          <h3>Propose a new price</h3>
          <p className="small muted" style={{ margin: 0 }}>It applies only after a different admin approves it, from the start date you choose.</p>
          <div><label htmlFor="fc">Fee</label><select id="fc" value={form.code} onChange={set('code')}>{Object.entries(FEE_NAMES).map(([k, v]) => <option key={k} value={k}>{v}</option>)}</select></div>
          <div className="grid" style={{ gridTemplateColumns: 'repeat(auto-fit,minmax(140px,1fr))' }}>
            <div><label htmlFor="fr">{isShare(form.code) ? "Egypt Post's share of SWNTQ's fee %" : 'Rate %'}</label><input id="fr" type="number" step="0.0001" min="0" max={isShare(form.code) ? 100 : undefined} value={form.rate} onChange={set('rate')} /></div>
            <div><label htmlFor="ff">Fixed (EGP)</label><input id="ff" type="number" step="0.01" min="0" value={form.fixed} onChange={set('fixed')} /></div>
            <div><label htmlFor="fmin">Minimum (EGP)</label><input id="fmin" type="number" step="0.01" min="0" value={form.min} onChange={set('min')} /></div>
            <div><label htmlFor="fmax">Maximum (EGP)</label><input id="fmax" type="number" step="0.01" min="0" value={form.max} onChange={set('max')} /></div>
            <div><label htmlFor="ft">Tax on the fee %</label><input id="ft" type="number" step="0.01" min="0" value={form.tax} onChange={set('tax')} /></div>
          </div>
          <div><label htmlFor="ffrom">Starts</label><input id="ffrom" type="datetime-local" value={form.from} onChange={set('from')} required /></div>
          <div><label htmlFor="fnote">Note</label><input id="fnote" value={form.note} onChange={set('note')} placeholder="e.g. Egypt Post letter of 1 Jan 2027" /></div>
          <div><button className="primary" disabled={busy}>Propose</button></div>
        </form>
      )}
    </div>
  )
}

/** What a sale costs and who gets what, under the prices in force now. Same rounding as the server (half-up). */
function FeeExample({ rules }: { rules: FeeRule[] }) {
  const nowIso = new Date().toISOString()
  const current = (code: string) => rules.filter(r => r.code === code && r.effectiveFrom <= nowIso).sort((a, b) => b.effectiveFrom.localeCompare(a.effectiveFrom))[0]
  const fee = current('MERCHANT_FEE'); const share = current('EGYPT_POST_FEE_SHARE')
  if (!fee) return null
  const round = (x: number) => Math.floor(x + 0.5)
  const rows = [6_500, 50_000, 500_000].map(sale => {
    let f = sale * Number(fee.rateBps) / 10_000 + fee.fixedAmount
    if (fee.minAmount != null) f = Math.max(f, fee.minAmount)
    if (fee.maxAmount != null) f = Math.min(f, fee.maxAmount)
    const total = round(f * (1 + Number(fee.taxBps) / 10_000))
    const post = share ? Math.min(total, round(total * Number(share.rateBps) / 10_000)) : 0
    return { sale, total, post, swntq: total - post, merchant: sale - total }
  })
  return (
    <div className="scroll">
      <table>
        <thead><tr><th className="num">Sale</th><th className="num">Merchant receives</th><th className="num">SWNTQ fee</th><th className="num">Egypt Post share</th><th className="num">SWNTQ keeps</th></tr></thead>
        <tbody>{rows.map(r => (
          <tr key={r.sale}><td className="num">{egp(r.sale)}</td><td className="num">{egp(r.merchant)}</td><td className="num">{egp(r.total)}</td><td className="num">{egp(r.post)}</td><td className="num">{egp(r.swntq)}</td></tr>
        ))}</tbody>
      </table>
    </div>
  )
}

// ------------------------------------------------------------------ settlement

function Settlement() {
  const me = useMe()
  const reports = useLoad(() => get<Report[]>('/v1/admin/settlement/reports'), [])
  const exceptions = useLoad(() => get<ReconException[]>('/v1/admin/settlement/exceptions'), [])
  const [csv, setCsv] = useState<{ date: string; text: string } | null>(null)
  const [fix, setFix] = useState<ReconException | null>(null)
  const [resolution, setResolution] = useState('')
  const [outcome, setOutcome] = useState('RESOLVED')
  const [sending, setSending] = useState<Report | null>(null)
  const [via, setVia] = useState('')
  const [sentNote, setSentNote] = useState('')
  const { busy, run } = useAction()

  const download = (date: string) => get<string>(`/v1/admin/settlement/report.csv?date=${date}&download=true`).then(text => {
    const a = document.createElement('a')
    a.href = URL.createObjectURL(new Blob([text], { type: 'text/csv;charset=utf-8' }))
    a.download = `swntq-daily-recon-${date}.csv`
    a.click()
    setTimeout(() => URL.revokeObjectURL(a.href), 1000)
  })

  const markSent = (e: FormEvent) => {
    e.preventDefault()
    run(() => post(`/v1/admin/settlement/reports/${sending!.businessDate}/sent`, { via, note: sentNote || null }), 'Recorded as sent')
      .then(ok => { if (ok) { setSending(null); setVia(''); setSentNote(''); reports.reload() } })
  }

  const resolve = (e: FormEvent) => {
    e.preventDefault()
    run(() => post(`/v1/admin/settlement/exceptions/${fix!.id}/resolve`, { status: outcome, resolution }), 'Exception closed')
      .then(ok => { if (ok) { setFix(null); setResolution(''); exceptions.reload() } })
  }

  return (
    <div className="stack">
      <section className="stack">
        <h2>Open differences with Egypt Post</h2>
        {!exceptions.data ? <Loading error={exceptions.error} /> : exceptions.data.length === 0 ? <p className="muted">None. Every figure matches Egypt Post's statements.</p> : (
          <div className="scroll"><table>
            <thead><tr><th>Business day</th><th>Difference</th><th className="num">SWNTQ</th><th className="num">Egypt Post</th><th>Settle by</th><th></th></tr></thead>
            <tbody>{exceptions.data.map(x => (
              <tr key={x.id}><td style={{ whiteSpace: 'nowrap' }}>{businessDay(x.businessDate)}</td><td>{label(x.kind)}<div className="small muted">{x.detail}</div></td>
                <td className="num">{egp(x.amountOurs)}</td><td className="num">{egp(x.amountTheirs)}</td><td style={{ whiteSpace: 'nowrap' }}>{x.dueDate ? businessDay(x.dueDate) : '—'}</td>
                <td>{can(me, 'OPERATOR') && <button onClick={() => setFix(x)}>Close…</button>}</td></tr>
            ))}</tbody>
          </table></div>
        )}
      </section>
      <section className="stack">
        <h2>Daily reports for Egypt Post</h2>
        <p className="muted small" style={{ margin: 0 }}>Made each working morning for the day before: every debit (QR and payment links), reversal, refund and transfer, with SWNTQ's fee and Egypt Post's share on each line. Until Egypt Post has an API to receive it, a report shows <b>Ready</b>: download it, send it, then record how you sent it.</p>
        {!reports.data ? <Loading error={reports.error} /> : (
          <div className="scroll"><table>
            <thead><tr><th>Business day</th><th className="num">In-app debits</th><th className="num">Refunds</th><th className="num">SWNTQ fees</th><th className="num">Egypt Post share</th><th className="num">Cash top-ups</th><th className="num">Due to bank</th><th>Status</th><th></th></tr></thead>
            <tbody>{reports.data.map(r => (
              <tr key={r.businessDate}><td style={{ whiteSpace: 'nowrap' }}>{businessDay(r.businessDate)}</td>
                <td className="num">{egp(r.debitAmount)}<div className="small muted">{r.debitCount} payments{r.reversalCount ? ` · ${r.reversalCount} reversed` : ''}</div></td>
                <td className="num">{egp(r.refundAmount ?? 0)}<div className="small muted">{r.refundCount ?? 0} refunds</div></td>
                <td className="num">{egp(r.swntqFees ?? 0)}</td><td className="num">{egp(r.feeShare ?? 0)}</td>
                <td className="num">{egp(r.cashAmount)}<div className="small muted">{r.cashCount} top-ups</div></td>
                <td className="num"><b>{egp(r.expectedNetToBank)}</b><div className="small muted">{businessDay(r.expectedValueDate)}</div></td>
                <td><Pill v={r.submitStatus} />{r.sentVia && <div className="small muted">{r.sentVia}</div>}</td>
                <td style={{ whiteSpace: 'nowrap' }}>
                  <button className="link" onClick={() => get<string>('/v1/admin/settlement/report.csv?date=' + r.businessDate).then(text => setCsv({ date: r.businessDate, text }))}>View</button>{' '}
                  <button className="link" onClick={() => download(r.businessDate)}>Download</button>{' '}
                  {can(me, 'OPERATOR') && (r.submitStatus === 'READY' || r.submitStatus === 'FAILED') && <button onClick={() => setSending(r)}>Mark as sent…</button>}
                </td></tr>
            ))}</tbody>
          </table></div>
        )}
      </section>
      <Modal open={!!csv} title={csv ? 'Report for ' + businessDay(csv.date) : ''} onClose={() => setCsv(null)}>
        <pre>{csv?.text}</pre><div className="row">{csv && <Copy text={csv.text} />}<button onClick={() => setCsv(null)}>Close</button></div>
      </Modal>
      <Modal open={!!sending} title={sending ? 'Record the report for ' + businessDay(sending.businessDate) + ' as sent' : ''} onClose={() => setSending(null)}>
        <form onSubmit={markSent} className="stack">
          <p className="small" style={{ margin: 0 }}>Fingerprint (SHA-256) of the file you sent: <code style={{ wordBreak: 'break-all' }}>{sending?.sha256}</code></p>
          <div><label htmlFor="via">How it was sent</label><input id="via" value={via} onChange={e => setVia(e.target.value)} required maxLength={40} placeholder="e.g. e-mail to the settlement desk" /></div>
          <div><label htmlFor="sn">Note (optional)</label><input id="sn" value={sentNote} onChange={e => setSentNote(e.target.value)} maxLength={200} /></div>
          <div className="row"><button className="primary" disabled={busy}>Record as sent</button><button type="button" onClick={() => setSending(null)}>Cancel</button></div>
        </form>
      </Modal>
      <Modal open={!!fix} title="Close this difference" onClose={() => setFix(null)}>
        <form onSubmit={resolve} className="stack">
          <p className="small" style={{ margin: 0 }}>{fix?.detail}</p>
          <div className="seg" role="group" aria-label="Outcome">{['RESOLVED', 'WRITTEN_OFF'].map(o => <button type="button" key={o} aria-pressed={outcome === o} onClick={() => setOutcome(o)}>{label(o)}</button>)}</div>
          <div><label htmlFor="res">What was agreed</label><textarea id="res" value={resolution} onChange={e => setResolution(e.target.value)} required placeholder="e.g. Egypt Post corrected its statement on 15 Dec" /></div>
          <div className="row"><button className="primary" disabled={busy}>Close difference</button><button type="button" onClick={() => setFix(null)}>Cancel</button></div>
        </form>
      </Modal>
    </div>
  )
}

function PrefundView() {
  const { data, error } = useLoad(() => get<Prefund>('/v1/admin/treasury/prefund'), [])
  if (!data) return <Loading error={error} />
  const share = data.balance != null && data.required ? Math.min(100, (data.balance / (data.required * 1.5)) * 100) : 0
  const mark = (100 / 1.5)
  return (
    <div className="stack" style={{ maxWidth: 760 }}>
      <div className="row"><Pill v={data.level} /><span>{data.detail}</span></div>
      <p className="muted small" style={{ margin: 0 }}>The contract requires SWNTQ's account at Egypt Post to hold at least one day of debits. Required = the busiest recent day, never below the floor.</p>
      <div className="tiles">
        <div className="tile"><b>{egp(data.balance)}</b><span>balance at Egypt Post</span></div>
        <div className="tile"><b>{egp(data.required)}</b><span>required</span></div>
      </div>
      <div aria-hidden="true" style={{ position: 'relative', height: 18, background: 'var(--zone)', borderRadius: 9, overflow: 'hidden' }}>
        <div style={{ width: share + '%', height: '100%', background: data.level === 'OK' ? 'var(--ok)' : data.level === 'WARNING' ? 'var(--warn)' : 'var(--bad)' }} />
        <div style={{ position: 'absolute', insetBlock: 0, insetInlineStart: mark + '%', width: 2, background: 'var(--ink)' }} />
      </div>
      <p className="small muted" style={{ margin: 0 }}>The line marks the required amount. Busiest day: in-app debits {egp(data.busiestDayDebits)}, merchant payouts {egp(data.busiestDayPayouts)}.</p>
    </div>
  )
}
