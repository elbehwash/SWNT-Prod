package com.swntq.identity

import com.swntq.common.BadRequest

/** Egyptian mobile numbers: 010, 011, 012, 015 + 8 digits. Stored as +201XXXXXXXXX. */
object Phone {
    private val pattern = Regex("^(?:\\+20|0020|20|0)?(1[0125]\\d{8})$")

    fun normalize(raw: String): String {
        val digits = raw.replace(Regex("[\\s-]"), "")
        val m = pattern.matchEntire(digits) ?: throw BadRequest("invalid_phone", "Enter an Egyptian mobile number")
        return "+20" + m.groupValues[1]
    }
}
