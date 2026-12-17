var Swntq = (() => {
  var __defProp = Object.defineProperty;
  var __getOwnPropDesc = Object.getOwnPropertyDescriptor;
  var __getOwnPropNames = Object.getOwnPropertyNames;
  var __hasOwnProp = Object.prototype.hasOwnProperty;
  var __defNormalProp = (obj, key, value) => key in obj ? __defProp(obj, key, { enumerable: true, configurable: true, writable: true, value }) : obj[key] = value;
  var __export = (target, all) => {
    for (var name in all)
      __defProp(target, name, { get: all[name], enumerable: true });
  };
  var __copyProps = (to, from, except, desc) => {
    if (from && typeof from === "object" || typeof from === "function") {
      for (let key of __getOwnPropNames(from))
        if (!__hasOwnProp.call(to, key) && key !== except)
          __defProp(to, key, { get: () => from[key], enumerable: !(desc = __getOwnPropDesc(from, key)) || desc.enumerable });
    }
    return to;
  };
  var __toCommonJS = (mod) => __copyProps(__defProp({}, "__esModule", { value: true }), mod);
  var __publicField = (obj, key, value) => __defNormalProp(obj, typeof key !== "symbol" ? key + "" : key, value);

  // demo/src/engine.ts
  var engine_exports = {};
  __export(engine_exports, {
    ACCOUNTS: () => ACCOUNTS,
    BP_PER_UNIT: () => BP_PER_UNIT,
    CURRENCY: () => CURRENCY,
    FeeError: () => FeeError,
    MAX_PIASTRES: () => MAX_PIASTRES,
    MoneyError: () => MoneyError,
    PAYMENT_METHODS: () => PAYMENT_METHODS,
    SUGGESTED_DEFAULT_RULE: () => SUGGESTED_DEFAULT_RULE,
    SYSTEM_ACCOUNTS: () => SYSTEM_ACCOUNTS,
    accountSpec: () => accountSpec,
    assertBasisPoints: () => assertBasisPoints,
    assertPiastres: () => assertPiastres,
    assertPositive: () => assertPositive,
    businessDate: () => businessDate,
    capturedPaymentLines: () => capturedPaymentLines,
    clamp: () => clamp,
    computeFees: () => computeFees,
    formatEgp: () => formatEgp,
    merchantPayable: () => merchantPayable,
    merchantPayoutLines: () => merchantPayoutLines,
    parseEgp: () => parseEgp,
    percentOf: () => percentOf,
    postFeeSettlementLines: () => postFeeSettlementLines,
    postOwnRateFee: () => postOwnRateFee,
    quote: () => quote,
    revenueSweepLines: () => revenueSweepLines,
    selectRule: () => selectRule,
    shareOf: () => shareOf,
    sum: () => sum,
    toDecimalString: () => toDecimalString,
    unmatchedPostCreditLines: () => unmatchedPostCreditLines,
    validateRule: () => validateRule
  });

  // packages/money/src/index.ts
  var CURRENCY = "EGP";
  var MAX_PIASTRES = 1e12;
  var BP_PER_UNIT = 1e4;
  var MoneyError = class extends Error {
    constructor() {
      super(...arguments);
      __publicField(this, "name", "MoneyError");
    }
  };
  function assertPiastres(value, label = "amount") {
    if (!Number.isSafeInteger(value)) {
      throw new MoneyError(`${label} must be a whole number of piastres, got ${value}`);
    }
    if (Math.abs(value) > MAX_PIASTRES) {
      throw new MoneyError(`${label} exceeds the maximum of ${MAX_PIASTRES} piastres`);
    }
  }
  function assertPositive(value, label = "amount") {
    assertPiastres(value, label);
    if (value <= 0) throw new MoneyError(`${label} must be greater than zero`);
  }
  function assertBasisPoints(value, label = "rate") {
    if (!Number.isSafeInteger(value) || value < 0 || value > BP_PER_UNIT) {
      throw new MoneyError(`${label} must be a whole number of basis points between 0 and 10000`);
    }
  }
  function divRoundHalfUp(numerator, denominator) {
    if (denominator <= 0n) throw new MoneyError("denominator must be positive");
    const negative = numerator < 0n;
    const abs = negative ? -numerator : numerator;
    const q = (abs * 2n + denominator) / (denominator * 2n);
    return negative ? -q : q;
  }
  function percentOf(amount, rate) {
    assertPiastres(amount);
    assertBasisPoints(rate);
    return Number(divRoundHalfUp(BigInt(amount) * BigInt(rate), BigInt(BP_PER_UNIT)));
  }
  var shareOf = percentOf;
  function clamp(value, min, max) {
    let v = value;
    if (min != null && v < min) v = min;
    if (max != null && v > max) v = max;
    return v;
  }
  var AMOUNT_RE = /^(\d{1,11})(?:\.(\d{1,2}))?$/;
  function parseEgp(text) {
    const m = AMOUNT_RE.exec(text.trim());
    if (!m) throw new MoneyError(`not a valid EGP amount: "${text}"`);
    const pounds = Number(m[1]);
    const frac = (m[2] ?? "").padEnd(2, "0");
    const value = pounds * 100 + Number(frac);
    assertPiastres(value);
    return value;
  }
  function toDecimalString(amount) {
    assertPiastres(amount);
    const negative = amount < 0;
    const abs = Math.abs(amount);
    const pounds = Math.trunc(abs / 100);
    const pt = abs % 100;
    return `${negative ? "-" : ""}${pounds}.${pt.toString().padStart(2, "0")}`;
  }
  function formatEgp(amount, locale = "en") {
    return new Intl.NumberFormat(locale === "ar" ? "ar-EG" : "en-EG", {
      style: "currency",
      currency: CURRENCY,
      minimumFractionDigits: 2
    }).format(amount / 100);
  }
  function sum(values) {
    let total = 0;
    for (const v of values) {
      assertPiastres(v);
      total += v;
    }
    assertPiastres(total, "sum");
    return total;
  }

  // packages/fees/src/index.ts
  var PAYMENT_METHODS = [
    "qr",
    "approval",
    "link",
    "otp",
    "nfc",
    "transfer",
    "cash_collection"
  ];
  var FeeError = class extends Error {
    constructor(code, message) {
      super(message);
      this.code = code;
      __publicField(this, "name", "FeeError");
    }
  };
  function validateRule(rule) {
    const fail = (msg) => {
      throw new FeeError("invalid_rule", `fee rule ${rule.id}: ${msg}`);
    };
    try {
      assertBasisPoints(rule.swntqFee.rateBp, "swntqFee.rateBp");
      assertPiastres(rule.swntqFee.fixed, "swntqFee.fixed");
      assertBasisPoints(rule.vatRateBp, "vatRateBp");
      if (rule.swntqFee.fixed < 0) fail("fixed fee cannot be negative");
      for (const [k, v] of [
        ["swntqFee.min", rule.swntqFee.min],
        ["swntqFee.max", rule.swntqFee.max],
        ["minAmount", rule.minAmount],
        ["maxAmount", rule.maxAmount]
      ]) {
        if (v != null) {
          assertPiastres(v, k);
          if (v < 0) fail(`${k} cannot be negative`);
        }
      }
      if (rule.swntqFee.min != null && rule.swntqFee.max != null && rule.swntqFee.min > rule.swntqFee.max)
        fail("swntqFee.min is greater than swntqFee.max");
      if (rule.minAmount != null && rule.maxAmount != null && rule.minAmount > rule.maxAmount)
        fail("minAmount is greater than maxAmount");
      if (rule.swntqFeePayer === "split") {
        if (rule.customerShareBp == null) fail("split rules need customerShareBp");
        assertBasisPoints(rule.customerShareBp, "customerShareBp");
      }
      const pf = rule.postFee;
      if (pf.model === "own_rate") {
        assertBasisPoints(pf.rateBp, "postFee.rateBp");
        if (pf.min != null) assertPiastres(pf.min, "postFee.min");
        if (pf.max != null) assertPiastres(pf.max, "postFee.max");
        if (pf.min != null && pf.max != null && pf.min > pf.max)
          fail("postFee.min is greater than postFee.max");
        if (pf.tierSize != null) assertPositive(pf.tierSize, "postFee.tierSize");
      } else if (pf.model === "share_of_swntq_fee") {
        assertBasisPoints(pf.shareBp, "postFee.shareBp");
      }
      if (rule.validTo && rule.validTo <= rule.validFrom) fail("validTo must be after validFrom");
    } catch (e) {
      if (e instanceof FeeError) throw e;
      fail(e.message);
    }
  }
  function specificity(rule) {
    const s = rule.scope;
    return (s.merchantId ? 16 : 0) + (s.planId ? 8 : 0) + (s.merchantCategory ? 4 : 0) + (s.method ? 2 : 0) + (rule.minAmount != null || rule.maxAmount != null ? 1 : 0);
  }
  function matches(rule, ctx) {
    const s = rule.scope;
    if (s.merchantId && s.merchantId !== ctx.merchantId) return false;
    if (s.planId && s.planId !== ctx.planId) return false;
    if (s.merchantCategory && s.merchantCategory !== ctx.merchantCategory) return false;
    if (s.method && s.method !== ctx.method) return false;
    if (rule.minAmount != null && ctx.amount < rule.minAmount) return false;
    if (rule.maxAmount != null && ctx.amount > rule.maxAmount) return false;
    if (ctx.at < rule.validFrom) return false;
    if (rule.validTo && ctx.at >= rule.validTo) return false;
    return true;
  }
  function selectRule(rules, ctx) {
    let best;
    for (const rule of rules) {
      if (!matches(rule, ctx)) continue;
      if (!best) {
        best = rule;
        continue;
      }
      const a = specificity(rule);
      const b = specificity(best);
      if (a > b || a === b && rule.validFrom > best.validFrom || a === b && rule.validFrom.getTime() === best.validFrom.getTime() && rule.version > best.version) {
        best = rule;
      }
    }
    if (!best) {
      throw new FeeError(
        "no_rule",
        `no active fee rule for method ${ctx.method} and amount ${ctx.amount}`
      );
    }
    return best;
  }
  function postOwnRateFee(amount, spec) {
    const tier = spec.tierSize ?? null;
    if (tier == null || amount <= tier) {
      return clamp(percentOf(amount, spec.rateBp), spec.min, spec.max);
    }
    const fullTiers = Math.floor(amount / tier);
    const remainder = amount - fullTiers * tier;
    const perFullTier = clamp(percentOf(tier, spec.rateBp), spec.min, spec.max);
    const last = remainder > 0 ? clamp(percentOf(remainder, spec.rateBp), spec.min, spec.max) : 0;
    return fullTiers * perFullTier + last;
  }
  function computeFees(rule, amount) {
    try {
      assertPositive(amount);
    } catch (e) {
      throw new FeeError("invalid_amount", e.message);
    }
    validateRule(rule);
    const swntqFeeGross = clamp(
      percentOf(amount, rule.swntqFee.rateBp) + rule.swntqFee.fixed,
      rule.swntqFee.min,
      rule.swntqFee.max
    );
    const vat = percentOf(swntqFeeGross, rule.vatRateBp);
    let swntqFeeFromCustomer;
    let vatFromCustomer;
    switch (rule.swntqFeePayer) {
      case "merchant":
        swntqFeeFromCustomer = 0;
        vatFromCustomer = 0;
        break;
      case "customer":
        swntqFeeFromCustomer = swntqFeeGross;
        vatFromCustomer = vat;
        break;
      case "split":
        swntqFeeFromCustomer = percentOf(swntqFeeGross, rule.customerShareBp);
        vatFromCustomer = percentOf(swntqFeeFromCustomer, rule.vatRateBp);
        if (vatFromCustomer > vat) vatFromCustomer = vat;
        break;
    }
    let postFee = 0;
    let postFeeFromCustomer = 0;
    const pf = rule.postFee;
    if (pf.model === "own_rate") {
      postFee = postOwnRateFee(amount, pf);
      if (pf.paidBy === "customer") postFeeFromCustomer = postFee;
    } else if (pf.model === "share_of_swntq_fee") {
      postFee = percentOf(swntqFeeGross, pf.shareBp);
    }
    const customerPays = amount + swntqFeeFromCustomer + vatFromCustomer + postFeeFromCustomer;
    const merchantReceives = amount - (swntqFeeGross - swntqFeeFromCustomer) - (vat - vatFromCustomer);
    const swntqNet = swntqFeeGross - (postFee - postFeeFromCustomer);
    if (merchantReceives < 0) {
      throw new FeeError(
        "fees_exceed_amount",
        `fees (${amount - merchantReceives}) exceed the payment amount (${amount})`
      );
    }
    assertPiastres(customerPays, "customerPays");
    return {
      ruleId: rule.id,
      ruleVersion: rule.version,
      amount,
      customerPays,
      merchantReceives,
      swntqFeeGross,
      swntqFeeFromCustomer,
      vat,
      vatFromCustomer,
      postFee,
      postFeeFromCustomer,
      swntqNet
    };
  }
  function quote(rules, ctx) {
    return computeFees(selectRule(rules, ctx), ctx.amount);
  }
  var SUGGESTED_DEFAULT_RULE = {
    name: "Default: Swntq 1% (merchant) + Egypt Post 0.7% min EGP 6 (customer)",
    scope: {},
    swntqFee: { rateBp: 100, fixed: 0 },
    swntqFeePayer: "merchant",
    postFee: { model: "own_rate", rateBp: 70, min: 600, tierSize: 5e6, paidBy: "customer" },
    vatRateBp: 1400
  };

  // packages/ledger/src/accounts.ts
  var ACCOUNTS = {
    /** Swntq's settlement (transit) current account at Egypt Post. Reconciles to Post's statement daily. */
    transit: "transit",
    /** Swntq's share of fees. Can go negative per payment when Post's minimum exceeds the Swntq fee. */
    swntqFeeRevenue: "swntq_fee_revenue",
    /** Egypt Post's fee or share, owed until Post deducts it or is paid in settlement. */
    postFeePayable: "post_fee_payable",
    /** VAT collected on Swntq's fee, paid to the Egyptian Tax Authority monthly. */
    vatPayable: "vat_payable",
    /** Swntq's own bank account (revenue and VAT swept out of transit on Post's T+2 cycle). */
    swntqBank: "swntq_bank",
    /** Unmatched items found by reconciliation. Must be zero after each day's work. */
    suspense: "suspense"
  };
  var SYSTEM_ACCOUNTS = [
    { code: ACCOUNTS.transit, name: "Transit (settlement) account at Egypt Post", type: "asset" },
    { code: ACCOUNTS.swntqFeeRevenue, name: "Swntq fee revenue", type: "revenue" },
    { code: ACCOUNTS.postFeePayable, name: "Egypt Post fee payable", type: "liability" },
    { code: ACCOUNTS.vatPayable, name: "VAT payable", type: "liability" },
    { code: ACCOUNTS.swntqBank, name: "Swntq bank account", type: "asset" },
    { code: ACCOUNTS.suspense, name: "Suspense (unmatched items)", type: "liability" }
  ];
  var MERCHANT_PREFIX = "merchant_payable:";
  var UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
  function merchantPayable(merchantId) {
    if (!UUID_RE.test(merchantId)) throw new Error(`merchant id must be a UUID, got ${merchantId}`);
    return `${MERCHANT_PREFIX}${merchantId.toLowerCase()}`;
  }
  function accountSpec(code) {
    const system = SYSTEM_ACCOUNTS.find((a) => a.code === code);
    if (system) return system;
    if (code.startsWith(MERCHANT_PREFIX)) {
      const merchantId = code.slice(MERCHANT_PREFIX.length);
      if (!UUID_RE.test(merchantId)) return void 0;
      return { code, name: `Merchant payable ${merchantId}`, type: "liability", merchantId };
    }
    return void 0;
  }

  // packages/ledger/src/templates.ts
  function line(account, direction, amount) {
    if (amount === 0) return [];
    if (amount < 0)
      return [{ account, direction: direction === "debit" ? "credit" : "debit", amount: -amount }];
    return [{ account, direction, amount }];
  }
  function capturedPaymentLines(merchantId, f, opts) {
    if (f.customerPays !== f.merchantReceives + f.postFee + f.swntqNet + f.vat) {
      throw new Error("fee figures do not add up to what the customer pays");
    }
    const lines = [
      ...line(ACCOUNTS.transit, "debit", f.customerPays),
      ...line(merchantPayable(merchantId), "credit", f.merchantReceives),
      ...line(ACCOUNTS.postFeePayable, "credit", f.postFee),
      ...line(ACCOUNTS.swntqFeeRevenue, "credit", f.swntqNet),
      ...line(ACCOUNTS.vatPayable, "credit", f.vat)
    ];
    if (opts.postFeeDeductedAtSource && f.postFee > 0) {
      lines.push(
        { account: ACCOUNTS.postFeePayable, direction: "debit", amount: f.postFee },
        { account: ACCOUNTS.transit, direction: "credit", amount: f.postFee }
      );
    }
    return lines;
  }
  function merchantPayoutLines(merchantId, amount) {
    return [
      { account: merchantPayable(merchantId), direction: "debit", amount },
      { account: ACCOUNTS.transit, direction: "credit", amount }
    ];
  }
  function postFeeSettlementLines(amount) {
    return [
      { account: ACCOUNTS.postFeePayable, direction: "debit", amount },
      { account: ACCOUNTS.transit, direction: "credit", amount }
    ];
  }
  function revenueSweepLines(amount) {
    return [
      { account: ACCOUNTS.swntqBank, direction: "debit", amount },
      { account: ACCOUNTS.transit, direction: "credit", amount }
    ];
  }
  function unmatchedPostCreditLines(amount) {
    return [
      { account: ACCOUNTS.transit, direction: "debit", amount },
      { account: ACCOUNTS.suspense, direction: "credit", amount }
    ];
  }

  // packages/ledger/src/business-date.ts
  function businessDate(at = /* @__PURE__ */ new Date(), timeZone = "Africa/Cairo") {
    const parts = new Intl.DateTimeFormat("en-CA", {
      timeZone,
      year: "numeric",
      month: "2-digit",
      day: "2-digit"
    }).formatToParts(at);
    const get = (t) => parts.find((p) => p.type === t).value;
    return `${get("year")}-${get("month")}-${get("day")}`;
  }
  return __toCommonJS(engine_exports);
})();
