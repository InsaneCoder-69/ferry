package io.github.ferry_mtp.ferry;

import java.util.Locale;

/**
 * D10 (owner, 12-11): UPI and bank apps refuse to pay while any app's Accessibility service is on, and people would
 * switch Ferry's control off for good to pay. So Ferry switches its own service off the moment one of them comes to
 * the front (FerryInput.pauseForPayment) and asks to be switched back on afterwards. Android lets a service turn
 * itself off, never back on, so the person does that with one tap from the notification.
 */
final class PayApps {
    private PayApps() {}

    /** Known payment and banking apps (India first: UPI; then common wallets and banks elsewhere). */
    static final String[] KNOWN = {
        "com.google.android.apps.nbu.paisa.user",   // Google Pay (India)
        "com.google.android.apps.walletnfcrel",     // Google Wallet
        "com.phonepe.app", "net.one97.paytm", "in.org.npci.upiapp", "com.dreamplug.androidapp", "com.mobikwik_new",
        "com.freecharge.android", "money.super.payments", "com.whatsapp.w4b.pay", "in.amazon.mShop.android.shopping.pay",
        "com.sbi.lotusintouch", "com.sbi.upi", "com.csam.icici.bank.imobile", "com.snapwork.hdfc", "com.hdfcbank.payzapp",
        "com.enstage.wibmo.hdfc", "com.axis.mobile", "com.msf.kbank.mobile", "com.bankofbaroda.mconnect",
        "com.infrasofttech.indianbank", "com.fss.pnbpsp", "com.fss.unbipsp", "com.idbibank.abhay_card", "com.yesbank",
        "com.kotak811mobilebankingapp.instantsavingsupiscanandpayrecharge", "com.mipay.wallet.in", "com.samsung.android.spay",
        "com.paypal.android.p2pmobile", "com.venmo", "com.squareup.cash", "com.revolut.revolut", "com.wise.android",
        // Major global banks and wallets (US, UK, EU, APAC, LATAM)
        "com.chase.sig.android", "com.infonow.bofa", "com.wf.wellsfargomobile", "com.citi.citimobile",
        "com.konylabs.capitalone", "com.americanexpress.android.acctsvcs.us", "com.usaa.mobile.android.usaa",
        "com.zellepay.zelle", "uk.co.hsbc.hsbcukmobilebanking", "com.barclays.android.barclaysmobilebanking",
        "com.grppl.android.shell.CMBlloydsTSB73", "com.rbs.mobile.android.natwest", "co.uk.getmondo",
        "com.starlingbank.android", "de.number26.android", "com.bunq.android", "com.ing.banking",
        "com.eg.android.AlipayGphone", "com.tencent.mm", "com.nu.production", "com.picpay",
        "com.mercadopago.wallet", "com.grabtaxi.passenger", "com.gojek.app",
    };

    static boolean is(String pkg) {
        if (pkg == null || pkg.isEmpty()) return false;
        for (String k : KNOWN) if (k.equals(pkg)) return true;
        // Most bank and UPI apps carry the word in a part of their name (com.xyzbank.mobile, in.abc.upi).
        for (String part : pkg.toLowerCase(Locale.ROOT).split("\\.")) {
            if (part.contains("bank") || part.equals("upi") || part.startsWith("upi") || part.endsWith("upi")) return true;
        }
        return false;
    }
}
