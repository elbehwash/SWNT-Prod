#!/usr/bin/env python3
"""
End-to-end check of a running proof of concept: a shop and a customer sign up, the customer links an Egypt Post
account in the simulator, pays by the shop's QR and by a payment link, and a declined payment leaves no trace.

    pip install cryptography
    python3 deploy/compose/smoke.py [http://localhost]          (the address of the web entry point)
"""
import base64
import hashlib
import json
import random
import sys
import urllib.error
import urllib.request
import uuid

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

BASE = (sys.argv[1] if len(sys.argv) > 1 else "http://localhost").rstrip("/")


class Device:
    def __init__(self, role, phone):
        self.role, self.phone, self.token = role, phone, None
        self.key = ec.generate_private_key(ec.SECP256R1())

    def call(self, method, path, body=None, headers=None):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(BASE + path, data=data, method=method)
        req.add_header("Content-Type", "application/json")
        if self.token:
            req.add_header("Authorization", "Bearer " + self.token)
        for k, v in (headers or {}).items():
            req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=40) as r:
                text = r.read().decode() or "{}"
                return r.status, json.loads(text)
        except urllib.error.HTTPError as e:
            text = e.read().decode() or "{}"
            return e.code, json.loads(text)

    def sign_in(self):
        _, otp = self.call("POST", "/v1/auth/otp/request", {"phone": self.phone})
        pub = self.key.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
        s, r = self.call("POST", "/v1/auth/otp/verify", {"phone": self.phone, "code": otp["devCode"], "role": self.role,
                                                         "deviceName": "smoke", "devicePublicKey": base64.b64encode(pub).decode()})
        assert s == 200, r
        self.token = r["accessToken"]

    def signed_post(self, path, body):
        raw = json.dumps(body).encode()
        key = str(uuid.uuid4())
        canonical = f"POST\n{path}\n{key}\n{hashlib.sha256(raw).hexdigest()}".encode()
        sig = base64.b64encode(self.key.sign(canonical, ec.ECDSA(hashes.SHA256()))).decode()
        req = urllib.request.Request(BASE + path, data=raw, method="POST")
        for k, v in {"Content-Type": "application/json", "Authorization": "Bearer " + self.token,
                     "Idempotency-Key": key, "X-Device-Signature": sig}.items():
            req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=40) as r:
                return r.status, json.loads(r.read().decode())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read().decode() or "{}")


def ok(cond, what):
    print(("PASS " if cond else "FAIL ") + what)
    if not cond:
        sys.exit(1)


phone = lambda prefix: prefix + str(random.randint(10_000_000, 99_999_999))
shop = Device("MERCHANT", phone("010"))
shop.sign_in()
s, m = shop.call("POST", "/v1/merchant", {"name": "Smoke Test Cafe", "category": "CAFE"})
ok(s == 200, "shop registered")

c = Device("CUSTOMER", phone("011"))
c.sign_in()
c.call("PUT", "/v1/me", {"fullName": "Mona Ahmed"})
c.call("PUT", "/v1/auth/pin", {"pin": "482913"})
s, link = c.call("POST", "/v1/egypt-post/link", {"nationalId": "29001011234567", "accountNumber": "1234567890"})
ok(s == 200 and link.get("mandateStatus") == "ACTIVE", f"Egypt Post account linked through the simulator ({link.get('accountMasked', link)})")
s, bad = c.call("POST", "/v1/egypt-post/link", {"nationalId": "29001011234567", "accountNumber": "1234567891"})
ok(s >= 400, "a savings account is refused")

_, dash = shop.call("GET", "/v1/merchant")
_, payee = c.call("POST", "/v1/qr/resolve", {"qr": dash["staticQr"]})
s, r = c.signed_post("/v1/payments", {"merchantCode": payee["merchantCode"], "amount": 25000, "pin": "482913"})
ok(s == 200 and r.get("source") == "EGYPT_POST_ACCOUNT" and r.get("egyptPostRef", "").startswith("EP"),
   f"EGP 250 paid from the Egypt Post account, Egypt Post ref {r.get('egyptPostRef')}, fee {r.get('fee')} piastres")

s, r = c.signed_post("/v1/payments", {"merchantCode": payee["merchantCode"], "amount": 1313, "pin": "482913"})
ok(s == 422, f"EGP 13.13 is declined by the simulator ({r.get('error', {}).get('code')})")

_, pl = shop.call("POST", "/v1/merchant/payment-links", {"amount": 12550, "note": "Delivery order 77"})
_, p2 = c.call("POST", "/v1/qr/resolve", {"qr": pl["url"]})
s, r = c.signed_post("/v1/payments", {"intentId": p2["intentId"], "pin": "482913"})
ok(s == 200, "payment link paid")
_, after = shop.call("GET", f"/v1/merchant/payment-links/{pl['id']}")
ok(after["status"] == "PAID", "the link shows Paid")

_, dash = shop.call("GET", "/v1/merchant")
ok(dash["pendingBalance"] == (25000 - 250) + (12550 - 126), f"shop's pending payout is EGP {dash['pendingBalance'] / 100:.2f} after the 1% fee")
_, hist = c.call("GET", "/v1/payments")
ok(len(hist) == 2, "the customer's history shows both payments")
print("All checks passed.")
