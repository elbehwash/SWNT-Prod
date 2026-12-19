package com.swntq.rails

import org.w3c.dom.Element
import java.io.StringWriter
import java.math.BigDecimal
import java.security.MessageDigest
import javax.xml.XMLConstants
import javax.xml.parsers.DocumentBuilderFactory
import javax.xml.transform.OutputKeys
import javax.xml.transform.TransformerFactory
import javax.xml.transform.dom.DOMSource
import javax.xml.transform.stream.StreamResult

/**
 * The XML messages of Egypt Post's existing SWNTQ API ("ENPO", IBM App Connect): register, payment/execute and
 * payment/reverse. Element names follow Egypt Post's test collection exactly, including its spelling
 * (BenficaryFees, regID). Amounts are decimal pounds on the wire and whole piastres everywhere else.
 */
object EnpoXml {
    /** Status values seen in Egypt Post's test collection. */
    const val OK = 0
    const val ALREADY_REGISTERED = 2
    const val REGISTRATION_NOT_FOUND = 11
    const val REFERENCE_NOT_FOUND = 15

    class XmlError(message: String) : RuntimeException(message)

    data class Account(val number: String, val status: String, val type: String) {
        /** Egypt Post's account type is Arabic free text: "جارى بدون عائد" is a current account, "توفير" savings. */
        val isCurrent: Boolean get() = type.replace('ى', 'ي').let { it.contains("جاري") || it.contains("current", ignoreCase = true) }
    }

    data class RegisterResp(val status: Int, val cause: String?, val regId: String?, val accounts: List<Account>)
    data class PaymentResp(val status: Int, val cause: String?, val refNum: String?)
    data class ReverseResp(val status: Int, val cause: String?)

    fun register(msgId: String, identityNum: String, mobileNum: String, customerName: String, customerType: String = "I") =
        doc("RegisterReq", "MsgId" to msgId, "IdentityNum" to identityNum, "MobileNum" to mobileNum,
            "CustomerName" to customerName, "CustomerType" to customerType)

    fun execute(
        msgId: String, trxId: String, regId: String, acctNum: String, amount: Long, beneficiaryFees: Long, companyFees: Long,
        trnsCode: String = "C", operationCode: String = "P",
    ) = doc("PaymentReq", "MsgId" to msgId, "TrxId" to trxId, "RegID" to regId, "AcctNum" to acctNum, "TrnsCode" to trnsCode,
        "OperationCode" to operationCode, "Amt" to egp(amount), "BenficaryFees" to egp(beneficiaryFees), "CompanyFees" to egp(companyFees))

    fun reverse(msgId: String, regId: String, orgTransId: String) =
        doc("ReverseReq", "MsgId" to msgId, "RegID" to regId, "OrgTransID" to orgTransId)

    fun parseRegister(xml: String): RegisterResp = root(xml, "RegisterResp").let { r ->
        val accounts = r.child("Accounts")?.let { a ->
            a.childElements().filter { it.tagName == "item" }.map {
                Account(it.text("AccountNumber") ?: throw XmlError("missing <AccountNumber>"), it.text("AccountStatus") ?: "", it.text("AccountType") ?: "")
            }
        } ?: emptyList()
        RegisterResp(r.status(), r.text("Cause"), r.text("regID"), accounts)
    }

    fun parsePayment(xml: String): PaymentResp = root(xml, "PaymentResp").let { r ->
        PaymentResp(r.status(), r.text("Cause"), r.text("RefNum")).also {
            if (it.status == OK && it.refNum.isNullOrBlank()) throw XmlError("success without <RefNum>")
        }
    }

    fun parseReverse(xml: String): ReverseResp = root(xml, "ReverseResp").let { ReverseResp(it.status(), it.text("Cause")) }

    /** Piastres to Egypt Post's decimal pounds: 50600 -> "506.00". */
    fun egp(piastres: Long): String = BigDecimal.valueOf(piastres, 2).toPlainString()

    /**
     * A stable transaction id for an idempotency key: the same payment retried after a timeout carries the same TrxId,
     * so Egypt Post can recognise it. 20 hex characters of SHA-256.
     */
    fun trxId(idempotencyKey: String): String =
        MessageDigest.getInstance("SHA-256").digest(idempotencyKey.toByteArray()).joinToString("") { "%02x".format(it) }.take(20)

    // ------------------------------------------------------------------ plumbing

    private fun doc(root: String, vararg fields: Pair<String, String>): String {
        val d = factory().newDocumentBuilder().newDocument()
        val r = d.createElement(root).also(d::appendChild)
        for ((k, v) in fields) r.appendChild(d.createElement(k).apply { textContent = v })
        val out = StringWriter()
        TransformerFactory.newInstance().apply { setAttribute(XMLConstants.ACCESS_EXTERNAL_DTD, ""); setAttribute(XMLConstants.ACCESS_EXTERNAL_STYLESHEET, "") }
            .newTransformer().apply {
                setOutputProperty(OutputKeys.ENCODING, "UTF-8")
                setOutputProperty(OutputKeys.INDENT, "no")
            }.transform(DOMSource(d), StreamResult(out))
        return out.toString()
    }

    /** No DTDs or external entities: an answer cannot make the parser read files or call out (XXE). */
    private fun factory() = DocumentBuilderFactory.newInstance().apply {
        setFeature("http://apache.org/xml/features/disallow-doctype-decl", true)
        setFeature("http://xml.org/sax/features/external-general-entities", false)
        setFeature("http://xml.org/sax/features/external-parameter-entities", false)
        setFeature(XMLConstants.FEATURE_SECURE_PROCESSING, true)
        isXIncludeAware = false
        isExpandEntityReferences = false
        isNamespaceAware = false
    }

    private fun root(xml: String, name: String): Element {
        val doc = try {
            factory().newDocumentBuilder().parse(xml.byteInputStream())
        } catch (e: Exception) {
            throw XmlError("unreadable XML: ${e.message}")
        }
        val r = doc.documentElement
        if (r.tagName != name) throw XmlError("expected <$name>, got <${r.tagName}>")
        return r
    }

    private fun Element.childElements(): List<Element> =
        (0 until childNodes.length).map { childNodes.item(it) }.filterIsInstance<Element>()

    private fun Element.child(name: String): Element? = childElements().firstOrNull { it.tagName == name }
    private fun Element.text(name: String): String? = child(name)?.textContent?.trim()?.ifEmpty { null }
    private fun Element.status(): Int =
        text("Status")?.toIntOrNull() ?: throw XmlError("missing or non-numeric <Status>")
}
