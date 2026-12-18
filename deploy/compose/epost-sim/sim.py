#!/usr/bin/env python3
"""
Egypt Post simulator for the SWNTQ proof of concept.

Speaks the same XML as Egypt Post's existing SWNTQ API (register, payment/execute, payment/reverse), so the
SWNTQ backend runs its real Egypt Post client against it. Everything is made up: fictional customers and
accounts from seed.json, balances kept in a JSON file. Never put real customer data here.

  GET  /                       a page with customers, accounts, balances and the last transactions
  POST /admin/topup            form: account, amount (EGP)   adds money to a simulated account
  POST /admin/customer         form: nationalId, name, account, balance (EGP)   adds a customer
  GET  /v1/health              health check (SWNTQ's console "Run test")
  POST /enpo/swntq/register | payment/execute | payment/reverse   the XML API

Test amounts: EGP 13.13 is declined, EGP 99.99 never answers in time (SWNTQ treats it as unknown and reverses).
"""
import html
import json
import os
import threading
import time
import uuid
import xml.etree.ElementTree as ET
from decimal import Decimal
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

DATA = os.environ.get("SIM_DATA", "/data/state.json")
SEED = os.environ.get("SIM_SEED", os.path.join(os.path.dirname(os.path.abspath(__file__)), "seed.json"))
PREFIX = os.environ.get("SIM_PATH", "/enpo/swntq").rstrip("/")
PORT = int(os.environ.get("SIM_PORT", "8070"))
lock = threading.Lock()


def load():
    if os.path.exists(DATA):
        with open(DATA, encoding="utf-8") as f:
            return json.load(f)
    with open(SEED, encoding="utf-8") as f:
        seed = json.load(f)
    return {"customers": seed["customers"], "registrations": {}, "transactions": []}


state = load()


def save():
    os.makedirs(os.path.dirname(DATA), exist_ok=True)
    tmp = DATA + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f, ensure_ascii=False, indent=1)
    os.replace(tmp, DATA)


def account(number):
    for c in state["customers"]:
        for a in c["accounts"]:
            if a["number"] == number:
                return c, a
    return None, None


def piastres(text):
    return int((Decimal(text or "0") * 100).to_integral_value())


def xml(root, **fields):
    r = ET.Element(root)
    for k, v in fields.items():
        if k == "Accounts":
            acc = ET.SubElement(r, "Accounts")
            for a in v:
                item = ET.SubElement(acc, "item")
                for kk, vv in a.items():
                    ET.SubElement(item, kk).text = str(vv)
        elif v is not None:
            ET.SubElement(r, k).text = str(v)
    return ET.tostring(r, encoding="unicode")


def parse(body):
    # The standard parser does not fetch external entities; DOCTYPEs are refused outright.
    if b"<!DOCTYPE" in body.upper():
        raise ValueError("DOCTYPE not allowed")
    root = ET.fromstring(body)
    return root.tag, {c.tag: (c.text or "").strip() for c in root}


def register(f):
    nid = f.get("IdentityNum", "")
    cust = next((c for c in state["customers"] if c["nationalId"] == nid), None)
    if cust is None:
        return xml("RegisterResp", Status=11, Cause="No Egypt Post customer with this national ID")
    reg = state["registrations"].get(nid)
    status = 2 if reg else 0
    if not reg:
        reg = state["registrations"][nid] = "REG" + uuid.uuid4().hex[:10].upper()
    accounts = [{"AccountNumber": a["number"], "AccountStatus": "فعال", "AccountType": a["type"]} for a in cust["accounts"]]
    return xml("RegisterResp", Status=status, Cause=None, regID=reg, Accounts=accounts)


def execute(f):
    trx = f.get("TrxId", "")
    done = next((t for t in state["transactions"] if t["trxId"] == trx and t["kind"] == "DEBIT"), None)
    if done:  # same TrxId again (a retry): the first answer, money moved once
        return xml("PaymentResp", Status=0, RefNum=done["refNum"])
    nid = next((n for n, r in state["registrations"].items() if r == f.get("RegID")), None)
    if nid is None:
        return xml("PaymentResp", Status=11, Cause="Registration not found")
    cust, acc = account(f.get("AcctNum", ""))
    if acc is None or cust["nationalId"] != nid:
        return xml("PaymentResp", Status=12, Cause="Account not found for this registration")
    amount = piastres(f.get("Amt"))
    if amount == 1313:
        return xml("PaymentResp", Status=51, Cause="Declined by Egypt Post (test amount 13.13)")
    if amount == 9999:
        time.sleep(30)
    charge = amount + piastres(f.get("BenficaryFees"))
    if acc["balance"] < charge:
        return xml("PaymentResp", Status=51, Cause="Insufficient balance")
    acc["balance"] -= charge
    ref = "EP" + time.strftime("%y%m%d") + uuid.uuid4().hex[:8].upper()
    state["transactions"].append({
        "kind": "DEBIT", "trxId": trx, "refNum": ref, "account": acc["number"], "amount": amount,
        "companyFees": piastres(f.get("CompanyFees")), "at": time.strftime("%Y-%m-%d %H:%M:%S"), "reversed": False,
    })
    return xml("PaymentResp", Status=0, RefNum=ref)


def reverse(f):
    org = f.get("OrgTransID", "")
    t = next((t for t in state["transactions"] if t["trxId"] == org and t["kind"] == "DEBIT"), None)
    if t is None:
        return xml("ReverseResp", Status=15, Cause="Reference not found")
    if not t["reversed"]:
        _, acc = account(t["account"])
        acc["balance"] += t["amount"]
        t["reversed"] = True
        state["transactions"].append({"kind": "REVERSAL", "trxId": org, "refNum": t["refNum"], "account": t["account"],
                                      "amount": t["amount"], "at": time.strftime("%Y-%m-%d %H:%M:%S")})
    return xml("ReverseResp", Status=0)


OPS = {"register": register, "payment/execute": execute, "payment/reverse": reverse}


def page():
    e = html.escape
    rows = "".join(
        f"<tr><td>{e(c['name'])}</td><td>{e(c['nationalId'])}</td><td>{e(a['number'])}</td><td>{e(a['type'])}</td>"
        f"<td class=n>{a['balance'] / 100:,.2f}</td><td>{'yes' if c['nationalId'] in state['registrations'] else ''}</td></tr>"
        for c in state["customers"] for a in c["accounts"])
    tx = "".join(
        f"<tr><td>{e(t['at'])}</td><td>{e(t['kind'])}</td><td>{e(t['refNum'])}</td><td>{e(t['account'])}</td>"
        f"<td class=n>{t['amount'] / 100:,.2f}</td><td>{'reversed' if t.get('reversed') else ''}</td></tr>"
        for t in reversed(state["transactions"][-50:]))
    return f"""<!doctype html><html><head><meta charset=utf-8><title>Egypt Post simulator</title>
<style>body{{font:14px system-ui;background:#0d0d0d;color:#eee;margin:24px}}h1{{color:#f47821}}table{{border-collapse:collapse;margin:8px 0 24px}}
td,th{{border-bottom:1px solid #333;padding:6px 10px;text-align:left}}.n{{text-align:right}}input,button{{padding:6px;margin:2px}}
button{{background:#f47821;border:0;color:#fff;border-radius:4px}}.note{{color:#aaa}}</style></head><body>
<h1>Egypt Post simulator</h1><p class=note>Fictional customers and money for the SWNTQ proof of concept. Not connected to Egypt Post.</p>
<h2>Customers and accounts</h2><table><tr><th>Name</th><th>National ID</th><th>Account</th><th>Type</th><th class=n>Balance EGP</th><th>Registered with SWNTQ</th></tr>{rows}</table>
<form method=post action=/admin/topup>Top up account <input name=account placeholder=account required> EGP <input name=amount size=8 required> <button>Add money</button></form>
<form method=post action=/admin/customer>New customer: <input name=nationalId placeholder="national ID (14 digits)" required pattern="\\d{{14}}">
<input name=name placeholder=name required> <input name=account placeholder="account number" required pattern="\\d{{6,16}}"> EGP <input name=balance size=8 value=5000> <button>Add</button></form>
<h2>Last transactions</h2><table><tr><th>Time</th><th>Kind</th><th>Reference</th><th>Account</th><th class=n>EGP</th><th></th></tr>{tx}</table>
</body></html>"""


class Handler(BaseHTTPRequestHandler):
    server_version = "EgyptPostSimulator"

    def send(self, code, body, ctype="application/xml; charset=utf-8"):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/v1/health":
            return self.send(200, '{"status":"UP"}', "application/json")
        if self.path in ("/", "/index.html"):
            with lock:
                return self.send(200, page(), "text/html; charset=utf-8")
        self.send(404, "not found", "text/plain")

    def do_POST(self):
        size = min(int(self.headers.get("Content-Length") or 0), 64_000)
        body = self.rfile.read(size)
        if self.path.startswith("/admin/"):
            f = {k: v[0].strip() for k, v in parse_qs(body.decode("utf-8")).items()}
            with lock:
                try:
                    if self.path == "/admin/topup":
                        _, acc = account(f.get("account", ""))
                        if acc:
                            acc["balance"] += piastres(f.get("amount"))
                    elif self.path == "/admin/customer" and f.get("nationalId", "").isdigit() and len(f["nationalId"]) == 14:
                        if account(f.get("account", ""))[1] is None:
                            state["customers"].append({"nationalId": f["nationalId"], "name": f.get("name", "")[:80], "phone": "",
                                                       "accounts": [{"number": f["account"], "type": "جارى بدون عائد", "balance": piastres(f.get("balance"))}]})
                    save()
                except Exception:  # bad form input: ignore and show the page again
                    pass
            self.send_response(303)
            self.send_header("Location", "/")
            self.end_headers()
            return
        op = self.path[len(PREFIX) + 1:] if self.path.startswith(PREFIX + "/") else None
        if op not in OPS:
            return self.send(404, "<Error>Unknown operation</Error>")
        try:
            _, f = parse(body)
        except Exception:
            return self.send(400, "<Error>Malformed XML</Error>")
        with lock:
            out = OPS[op](f)
            save()
        print(f"{time.strftime('%H:%M:%S')} {op} {f.get('TrxId') or f.get('IdentityNum', '')[:4] + '…' or ''} -> {out[:90]}", flush=True)
        self.send(200, out)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    with lock:
        save()
    print(f"Egypt Post simulator on :{PORT}, XML API at {PREFIX}/", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
