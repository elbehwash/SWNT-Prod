package com.swntq

import com.swntq.integrations.EtaFormat
import org.junit.jupiter.api.Test
import java.math.BigDecimal
import kotlin.test.assertEquals

class EtaFormatTest {
    @Test
    fun `serialization follows ETA's rules and survives a round trip`() {
        val doc = linkedMapOf<String, Any?>(
            "header" to linkedMapOf("receiptNumber" to "1", "uuid" to "", "previousUUID" to ""),
            "itemData" to listOf(linkedMapOf("quantity" to BigDecimal("1.00000"), "taxableItems" to listOf(linkedMapOf("taxType" to "T1", "rate" to BigDecimal("14.00"))))),
            "totalAmount" to BigDecimal("10.00000"),
        )
        assertEquals(
            "\"HEADER\"\"RECEIPTNUMBER\"\"1\"\"UUID\"\"\"\"PREVIOUSUUID\"\"\"\"ITEMDATA\"\"ITEMDATA\"\"QUANTITY\"\"1.00000\"\"TAXABLEITEMS\"\"TAXABLEITEMS\"\"TAXTYPE\"\"T1\"\"RATE\"\"14.00\"\"TOTALAMOUNT\"\"10.00000\"",
            EtaFormat.serialize(doc),
        )
        val exact = tools.jackson.databind.json.JsonMapper.builder().enable(tools.jackson.databind.DeserializationFeature.USE_BIG_DECIMAL_FOR_FLOATS).build()
        @Suppress("UNCHECKED_CAST")
        val back = exact.readValue(EtaFormat.json(doc), LinkedHashMap::class.java) as Map<String, Any?>
        assertEquals(EtaFormat.serialize(doc), EtaFormat.serialize(back))
        assertEquals(EtaFormat.uuid(doc), EtaFormat.uuid(back))
    }
}
