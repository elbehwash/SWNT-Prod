package com.swntq.calendar

import com.swntq.common.CAIRO
import com.swntq.common.args
import org.springframework.format.annotation.DateTimeFormat
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.GetMapping
import com.swntq.console.AuditLog
import com.swntq.console.consoleCaller
import jakarta.servlet.http.HttpServletRequest
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RestController
import java.math.BigDecimal
import java.math.RoundingMode
import java.sql.Date
import java.time.DayOfWeek
import java.time.Instant
import java.time.LocalDate

/**
 * Egypt Post working days: Sunday to Thursday, excluding official holidays.
 * A transaction on a Friday, Saturday or holiday belongs to the next working day (its business date),
 * and Egypt Post pays net collections one working day after the business date.
 */
@Service
class WorkingDays(private val jdbc: JdbcClient) {

    fun isWorkingDay(d: LocalDate): Boolean =
        d.dayOfWeek != DayOfWeek.FRIDAY && d.dayOfWeek != DayOfWeek.SATURDAY && !isHoliday(d)

    fun isHoliday(d: LocalDate): Boolean =
        jdbc.sql("SELECT COUNT(*) FROM business_holiday WHERE day = ?").args(Date.valueOf(d)).query(Int::class.java).single()!! > 0

    /** The business date of a moment: its Cairo calendar day, rolled forward to a working day. */
    fun businessDate(at: Instant): LocalDate = onOrAfter(at.atZone(CAIRO).toLocalDate())

    fun onOrAfter(d: LocalDate): LocalDate {
        var x = d
        while (!isWorkingDay(x)) x = x.plusDays(1)
        return x
    }

    fun nextWorkingDay(d: LocalDate): LocalDate = onOrAfter(d.plusDays(1))

    fun plusWorkingDays(d: LocalDate, n: Int): LocalDate {
        var x = d
        repeat(n) { x = nextWorkingDay(x) }
        return x
    }

    fun previousWorkingDay(d: LocalDate): LocalDate {
        var x = d.minusDays(1)
        while (!isWorkingDay(x)) x = x.minusDays(1)
        return x
    }

    fun holidays(year: Int): List<Map<String, Any>> =
        jdbc.sql("SELECT day, name FROM business_holiday WHERE EXTRACT(YEAR FROM day) = ? ORDER BY day").args(year)
            .query { rs, _ -> mapOf("day" to rs.getDate(1).toLocalDate(), "name" to rs.getString(2)) }.list()

    fun addHoliday(day: LocalDate, name: String) {
        jdbc.sql("INSERT INTO business_holiday (day, name) VALUES (?, ?) ON CONFLICT (day) DO UPDATE SET name = EXCLUDED.name")
            .args(Date.valueOf(day), name).update()
    }

    /**
     * Cost of asking Egypt Post to transfer before the contractual value date:
     * amount x (CBE overnight deposit rate / 360) x days early. Rate as a percentage, e.g. 21.0.
     */
    fun earlyTransferCost(amount: Long, overnightRatePercent: BigDecimal, daysEarly: Int): Long =
        BigDecimal.valueOf(amount).multiply(overnightRatePercent).multiply(BigDecimal.valueOf(daysEarly.toLong()))
            .divide(BigDecimal.valueOf(36_000), 0, RoundingMode.HALF_UP).longValueExact()
}

data class HolidayBody(@field:DateTimeFormat(iso = DateTimeFormat.ISO.DATE) val day: LocalDate, val name: String)

@RestController
@RequestMapping("/v1/admin/calendar")
class CalendarController(private val days: WorkingDays, private val audit: AuditLog) {
    @GetMapping("/holidays") fun holidays(@RequestParam year: Int) = days.holidays(year)
    @PostMapping("/holidays") fun add(@RequestBody b: HolidayBody, req: HttpServletRequest) = days.addHoliday(b.day, b.name).also {
        audit.record(consoleCaller(req), "HOLIDAY_ADDED", "calendar:${b.day}", mapOf("name" to b.name))
    }

    @GetMapping("/early-transfer-cost")
    fun earlyCost(@RequestParam amount: Long, @RequestParam overnightRatePercent: BigDecimal, @RequestParam daysEarly: Int) =
        mapOf("cost" to days.earlyTransferCost(amount, overnightRatePercent, daysEarly))
}
