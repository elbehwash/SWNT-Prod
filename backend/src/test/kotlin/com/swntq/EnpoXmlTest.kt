package com.swntq

import com.swntq.rails.EnpoXml
import org.junit.jupiter.api.Test
import kotlin.test.assertContains
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** Egypt Post's XML messages, with element names exactly as in Egypt Post's test collection. No database needed. */
class EnpoXmlTest {
    @Test
    fun `builds the payment request Egypt Post expects`() {
        val xml = EnpoXml.execute("m1", "t1", "123", "456", amount = 50_600, beneficiaryFees = 600, companyFees = 570)
        for (part in listOf("<PaymentReq>", "<MsgId>m1</MsgId>", "<TrxId>t1</TrxId>", "<RegID>123</RegID>", "<AcctNum>456</AcctNum>",
            "<TrnsCode>C</TrnsCode>", "<OperationCode>P</OperationCode>", "<Amt>506.00</Amt>", "<BenficaryFees>6.00</BenficaryFees>",
            "<CompanyFees>5.70</CompanyFees>")) assertContains(xml, part)
        assertContains(EnpoXml.register("m2", "29001011234567", "01012345678", "Mona & Co"), "<CustomerName>Mona &amp; Co</CustomerName>")
        assertContains(EnpoXml.reverse("m3", "123", "t1"), "<OrgTransID>t1</OrgTransID>")
    }

    @Test
    fun `reads register answers, keeping long ids as text`() {
        val r = EnpoXml.parseRegister(
            """<?xml version="1.0" encoding="UTF-8"?><RegisterResp><MsgId>m2</MsgId><Status>2</Status><Cause>already registered</Cause>
               <regID>9007199254740993123</regID><Accounts><item><AccountNumber>11112222333344</AccountNumber><AccountStatus>1</AccountStatus>
               <AccountType>جارى بدون عائد</AccountType></item><item><AccountNumber>55556666777788</AccountNumber><AccountStatus>1</AccountStatus>
               <AccountType>توفير</AccountType></item></Accounts></RegisterResp>""",
        )
        assertEquals(EnpoXml.ALREADY_REGISTERED, r.status)
        assertEquals("9007199254740993123", r.regId)
        assertEquals(2, r.accounts.size)
        assertTrue(r.accounts[0].isCurrent)
        assertFalse(r.accounts[1].isCurrent)
    }

    @Test
    fun `reads payment and reverse answers`() {
        assertEquals("REF-1", EnpoXml.parsePayment("<PaymentResp><Status>0</Status><RefNum>REF-1</RefNum></PaymentResp>").refNum)
        assertEquals(51, EnpoXml.parsePayment("<PaymentResp><Status>51</Status><Cause>no funds</Cause></PaymentResp>").status)
        assertEquals(EnpoXml.REFERENCE_NOT_FOUND, EnpoXml.parseReverse("<ReverseResp><Status>15</Status></ReverseResp>").status)
        // A success without a reference is not trusted: it is treated as an unreadable answer.
        assertFailsWith<EnpoXml.XmlError> { EnpoXml.parsePayment("<PaymentResp><Status>0</Status></PaymentResp>") }
        assertFailsWith<EnpoXml.XmlError> { EnpoXml.parsePayment("<RegisterResp><Status>0</Status></RegisterResp>") }
        assertFailsWith<EnpoXml.XmlError> { EnpoXml.parsePayment("not xml") }
    }

    @Test
    fun `refuses XML with a DOCTYPE (no external entities)`() {
        val evil = """<?xml version="1.0"?><!DOCTYPE r [<!ENTITY x SYSTEM "file:///etc/passwd">]><PaymentResp><Status>0</Status><RefNum>&x;</RefNum></PaymentResp>"""
        assertFailsWith<EnpoXml.XmlError> { EnpoXml.parsePayment(evil) }
    }

    @Test
    fun `the same idempotency key always gives the same TrxId`() {
        assertEquals(EnpoXml.trxId("pay:abc:1"), EnpoXml.trxId("pay:abc:1"))
        assertEquals(20, EnpoXml.trxId("pay:abc:1").length)
        assertFalse(EnpoXml.trxId("pay:abc:1") == EnpoXml.trxId("pay:abc:2"))
    }
}
