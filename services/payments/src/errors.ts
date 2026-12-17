/**
 * Errors as RFC 9457 problem details with a stable code and Arabic and English titles.
 */
import { Catch, HttpException, type ArgumentsHost, type ExceptionFilter } from '@nestjs/common';
import { randomUUID } from 'node:crypto';
import { ZodError } from 'zod';

const TITLES: Record<string, [en: string, ar: string, status: number]> = {
  validation_failed: ['The request is not valid', 'الطلب غير صحيح', 400],
  unauthorized: ['Authentication required', 'يلزم تسجيل الدخول', 401],
  forbidden: ['Not allowed', 'غير مسموح', 403],
  not_found: ['Not found', 'غير موجود', 404],
  idempotency_key_required: ['Idempotency-Key header is required', 'مطلوب مفتاح عدم التكرار', 400],
  idempotency_conflict: [
    'Idempotency-Key was used with a different request',
    'تم استخدام مفتاح عدم التكرار لطلب مختلف',
    409,
  ],
  request_in_progress: ['The same request is still being processed', 'الطلب نفسه قيد التنفيذ', 409],
  invalid_state: [
    'The payment cannot do that in its current state',
    'لا يمكن تنفيذ ذلك في حالة الدفع الحالية',
    409,
  ],
  payment_expired: ['The payment request has expired', 'انتهت صلاحية طلب الدفع', 410],
  account_not_eligible: [
    'This account cannot be used for Swntq payments',
    'لا يمكن استخدام هذا الحساب في مدفوعات سونتك',
    422,
  ],
  pin_required: ['Set a PIN first', 'يرجى تعيين رقم سري أولاً', 422],
  pin_invalid: ['Wrong PIN', 'الرقم السري غير صحيح', 401],
  otp_invalid: ['The code is wrong or has expired', 'الرمز غير صحيح أو منتهي الصلاحية', 401],
  limit_exceeded: ['This payment is above your limit', 'هذا المبلغ يتجاوز الحد المسموح', 422],
  fee_error: ['Fees could not be calculated', 'تعذر حساب الرسوم', 422],
  post_registration_failed: [
    'Egypt Post could not register this customer',
    'تعذر التسجيل لدى البريد المصري',
    422,
  ],
  post_unavailable: [
    'Swntq payments are temporarily unavailable, please use another method',
    'مدفوعات سونتك غير متاحة مؤقتًا، يرجى استخدام وسيلة أخرى',
    503,
  ],
  post_operation_unavailable: [
    'Egypt Post does not offer this operation yet',
    'البريد المصري لا يقدم هذه العملية بعد',
    501,
  ],
  post_outcome_unknown: [
    'Egypt Post did not confirm the result yet',
    'لم يؤكد البريد المصري النتيجة بعد',
    504,
  ],
  approval_required: ['A second person must approve this change', 'يلزم اعتماد شخص آخر', 409],
  not_supported: ['Not supported yet', 'غير مدعوم حاليًا', 422],
  internal_error: ['Something went wrong', 'حدث خطأ ما', 500],
};

export type ErrorCode = keyof typeof TITLES;

export class AppError extends Error {
  override name = 'AppError';
  constructor(
    public readonly code: ErrorCode,
    public readonly detail?: string,
    public readonly extra?: Record<string, unknown>,
  ) {
    super(detail ?? TITLES[code]?.[0] ?? code);
  }
  get status(): number {
    return TITLES[this.code]?.[2] ?? 500;
  }
}

export function problem(code: string, detail?: string, extra?: Record<string, unknown>) {
  const [en, ar, status] = TITLES[code] ?? TITLES.internal_error!;
  return {
    status,
    body: {
      type: `https://docs.swntq.com/errors/${code}`,
      code,
      title: en,
      title_ar: ar,
      status,
      ...(detail ? { detail } : {}),
      ...(extra ?? {}),
      request_id: randomUUID(),
    },
  };
}

@Catch()
export class ProblemFilter implements ExceptionFilter {
  catch(err: unknown, host: ArgumentsHost): void {
    const res = host.switchToHttp().getResponse();
    let p;
    if (err instanceof AppError) p = problem(err.code, err.detail, err.extra);
    else if (err instanceof ZodError)
      p = problem(
        'validation_failed',
        err.issues.map((i) => `${i.path.join('.') || 'body'}: ${i.message}`).join('; '),
      );
    else if (err instanceof HttpException) {
      const status = err.getStatus();
      const code =
        status === 404
          ? 'not_found'
          : status === 401
            ? 'unauthorized'
            : status === 403
              ? 'forbidden'
              : status < 500
                ? 'validation_failed'
                : 'internal_error';
      p = problem(code, err.message);
    } else {
      console.error(
        JSON.stringify({
          level: 'error',
          msg: 'unhandled error',
          error: String((err as Error)?.stack ?? err),
        }),
      );
      p = problem('internal_error');
    }
    res.status(p.status).type('application/problem+json').json(p.body);
  }
}
