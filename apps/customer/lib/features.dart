/// Product switches the server reports with the wallet (GET /v1/wallet).
class Features {
  Features._();

  /// A SWNTQ balance with cash top-ups. Off by default on the server: customers then pay straight from their
  /// Egypt Post account, and the app hides the balance, the top-up button and the choice of source.
  static bool storedValue = false;

  /// A payment link the app was opened with (https://pay.swntq.com/l/CODE on the web, or ?pay=CODE). Paid once
  /// the customer is signed in.
  static String? pendingLink = _linkFrom(Uri.base);

  static String? _linkFrom(Uri u) {
    final q = u.queryParameters['pay'];
    if (q != null && RegExp(r'^[A-Za-z0-9]{16}$').hasMatch(q)) return q;
    final i = u.pathSegments.indexOf('l');
    if (i >= 0 && i + 1 < u.pathSegments.length && RegExp(r'^[A-Za-z0-9]{16}$').hasMatch(u.pathSegments[i + 1])) return u.pathSegments[i + 1];
    return null;
  }
}
