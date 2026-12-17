/// Product switches the server reports with the wallet (GET /v1/wallet).
class Features {
  Features._();

  /// A SWNTQ balance with cash top-ups. Off by default on the server: customers then pay straight from their
  /// Egypt Post account, and the app hides the balance, the top-up button and the choice of source.
  static bool storedValue = false;
}
