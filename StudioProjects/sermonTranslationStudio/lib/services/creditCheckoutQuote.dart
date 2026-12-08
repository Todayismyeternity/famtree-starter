/// Display-only Studio quotation. All financial amounts are integer USD cents.
/// No tax rates or pricing calculations originate in the client.
class CreditCheckoutQuote {
  const CreditCheckoutQuote._({required this.requestId, required this.creditCents,
    required this.providerTaxCents, required this.businessTaxCents, required this.operatingCostCents, required this.salesTaxCents,
    required this.totalCents, required this.policyVersion, required this.expiresAt});

  final String requestId, policyVersion;
  final int creditCents, providerTaxCents, businessTaxCents, operatingCostCents, salesTaxCents, totalCents;
  final DateTime expiresAt;

  bool isCurrent(DateTime now) => now.isBefore(expiresAt);

  static CreditCheckoutQuote parse(Object? raw, {required String requestId, required int creditCents}) {
    if (!RegExp(r'^[a-f0-9]{48}$').hasMatch(requestId) || raw is! Map || raw['request_id'] != requestId || raw['currency'] != 'usd' ||
        raw['payment_mode'] != 'sandbox' || raw['credit_amount_cents'] != creditCents) {
      throw const FormatException('Checkout quotation identity or sandbox mode mismatch');
    }
    int cents(String key) {
      final value = raw[key];
      if (value is! int || value < 0 || value > 1000000000) {
        throw FormatException('Invalid checkout quotation amount: $key');
      }
      return value;
    }
    final credit = cents('credit_amount_cents');
    final provider = cents('provider_tax_recovery_cents');
    final business = cents('business_tax_recovery_cents');
    final operating = cents('operating_cost_recovery_cents');
    final sales = cents('sales_tax_cents');
    final total = cents('total_cents');
    final policy = raw['policy_version'];
    final expiry = raw['expires_at'];
    final expires = expiry is String && (expiry.endsWith('Z') || expiry.endsWith('+00:00')) ? DateTime.tryParse(expiry) : null;
    if (credit < 100 || credit > 100000 || total != credit + provider + business + operating + sales ||
        policy is! String || !const {'synthetic_test_only', 'synthetic_exempt_test_only'}.contains(policy) ||
        (policy == 'synthetic_exempt_test_only' && sales != 0) || expires == null || !expires.isUtc) {
      throw const FormatException('Invalid checkout quotation totals, policy or expiry');
    }
    return CreditCheckoutQuote._(requestId: requestId, creditCents: credit,
      providerTaxCents: provider, businessTaxCents: business, operatingCostCents: operating, salesTaxCents: sales,
      totalCents: total, policyVersion: policy, expiresAt: expires);
  }
}
