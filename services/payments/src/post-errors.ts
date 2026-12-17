import { PostError } from '@swntq/egypt-post';
import { AppError } from './errors.js';

export function postErrorToApp(e: PostError): AppError {
  switch (e.code) {
    case 'post_unavailable':
      return new AppError('post_unavailable', e.message);
    case 'post_operation_unavailable':
      return new AppError('post_operation_unavailable', e.message);
    default:
      return new AppError('post_outcome_unknown', e.message);
  }
}

/** Customer-facing reason for a Post rejection status. Codes beyond 51/52 are to be confirmed with Post. */
export function rejectionReason(status: number): {
  code: string;
  message: string;
  message_ar: string;
} {
  switch (status) {
    case 51:
      return {
        code: 'insufficient_balance',
        message: 'Insufficient balance in the Egypt Post account',
        message_ar: 'الرصيد غير كافٍ في حساب البريد',
      };
    case 52:
      return {
        code: 'account_blocked',
        message: 'The Egypt Post account is blocked',
        message_ar: 'حساب البريد موقوف',
      };
    case 11:
      return {
        code: 'registration_not_found',
        message: 'Egypt Post registration not found; relink your accounts',
        message_ar: 'التسجيل غير موجود لدى البريد، يرجى إعادة ربط الحسابات',
      };
    default:
      return {
        code: `post_rejected_${status}`,
        message: 'Egypt Post declined the payment',
        message_ar: 'رفض البريد المصري عملية الدفع',
      };
  }
}
