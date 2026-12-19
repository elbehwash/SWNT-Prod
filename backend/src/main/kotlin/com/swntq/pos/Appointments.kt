package com.swntq.pos

import com.swntq.common.BadRequest
import com.swntq.common.CAIRO
import com.swntq.common.Conflict
import com.swntq.common.NotFound
import com.swntq.common.Unprocessable
import com.swntq.common.args
import com.swntq.identity.User
import com.swntq.merchant.MerchantService
import org.springframework.context.ApplicationEventPublisher
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import java.sql.Timestamp
import java.time.Clock
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZonedDateTime
import java.util.UUID

data class Appointment(
    val id: UUID, val staffId: UUID, val staffName: String, val productId: UUID, val serviceName: String, val price: Long,
    val customerId: UUID?, val customerName: String?, val customerPhone: String?, val startsAt: Instant, val endsAt: Instant,
    val status: String, val channel: String, val note: String?, val orderId: UUID?, val shopName: String? = null, val shopCode: String? = null,
)

data class AppointmentBody(
    val id: UUID, val staffId: UUID, val productId: UUID, val startsAt: Instant, val customerName: String? = null,
    val customerPhone: String? = null, val note: String? = null,
)

data class AppointmentStatusBody(val status: String)

data class BookingBody(val id: UUID, val merchantCode: String, val productId: UUID, val staffId: UUID? = null, val startsAt: Instant, val note: String? = null)

/** A free start time and who is free then. */
data class Slot(val startsAt: Instant, val staff: List<Map<String, Any?>>)

/**
 * Services (salon, barber, clinic): a calendar per bookable staff member. Customers book from the app; the visit is paid
 * after it happens, by checking the appointment out into a POS order (cash, SWNTQ QR or store credit).
 */
@Service
class AppointmentService(
    private val jdbc: JdbcClient,
    private val catalog: CatalogService,
    private val orders: OrderService,
    private val access: PosAccess,
    private val audit: PosAudit,
    private val merchants: MerchantService,
    private val events: ApplicationEventPublisher,
    private val clock: Clock,
) {
    fun list(merchantId: UUID, date: LocalDate, days: Int = 1): List<Appointment> {
        val from = date.atStartOfDay(CAIRO).toInstant()
        val to = date.plusDays(days.coerceIn(1, 31).toLong()).atStartOfDay(CAIRO).toInstant()
        return query("a.merchant_id = ? AND a.starts_at >= ? AND a.starts_at < ?", listOf(merchantId, Timestamp.from(from), Timestamp.from(to)))
    }

    fun get(merchantId: UUID, id: UUID): Appointment =
        query("a.merchant_id = ? AND a.id = ?", listOf(merchantId, id)).firstOrNull() ?: throw NotFound("Appointment")

    /** Booked at the counter or on the phone. */
    @Transactional
    fun create(actor: PosActor, b: AppointmentBody): Appointment {
        access.require(actor, StaffRole.WAITER)
        query("a.id = ?", listOf(b.id)).firstOrNull()?.let { if (it.channel == "POS") return get(actor.merchantId, b.id) else throw Conflict("appointment_exists", "That id is used") }
        if (b.customerName.isNullOrBlank()) throw BadRequest("name_required", "Enter the customer's name")
        val service = service(actor.merchantId, b.productId)
        val ends = b.startsAt.plusSeconds(service.durationMinutes!! * 60L)
        lockFree(actor.merchantId, b.staffId, b.startsAt, ends, null)
        insert(b.id, actor.merchantId, b.staffId, service.id, null, b.customerName.trim(), b.customerPhone?.trim(), b.startsAt, ends, "POS", b.note)
        audit.log(actor, "APPOINTMENT_BOOKED", "appointment", b.id.toString(), mapOf("service" to service.name, "at" to b.startsAt.toString()))
        notice(actor.merchantId, b.id)
        return get(actor.merchantId, b.id)
    }

    @Transactional
    fun setStatus(actor: PosActor, id: UUID, status: String): Appointment {
        access.require(actor, StaffRole.WAITER)
        if (status !in setOf("BOOKED", "ARRIVED", "CANCELLED", "NO_SHOW")) throw BadRequest("invalid_status", "Status is BOOKED, ARRIVED, CANCELLED or NO_SHOW")
        val a = lock(actor.merchantId, id)
        if (a.status == "DONE" || a.status == "CANCELLED") throw Conflict("appointment_closed", "This appointment is ${a.status.lowercase()}")
        if (status == "BOOKED" && a.status != "ARRIVED" && a.status != "NO_SHOW") return a
        if (status == "BOOKED") lockFree(actor.merchantId, a.staffId, a.startsAt, a.endsAt, id)
        jdbc.sql("UPDATE pos_appointment SET status = ? WHERE id = ?").args(status, id).update()
        audit.log(actor, "APPOINTMENT_$status", "appointment", id.toString(), mapOf("service" to a.serviceName, "customer" to a.customerName))
        notice(actor.merchantId, id)
        return get(actor.merchantId, id)
    }

    /** The visit is over: makes the bill (a counter order with the service), ready to be paid. Doing it twice returns the same bill. */
    @Transactional
    fun checkout(actor: PosActor, id: UUID): Order {
        access.require(actor, StaffRole.CASHIER)
        val a = lock(actor.merchantId, id)
        if (a.orderId != null) return orders.get(actor.merchantId, a.orderId)
        if (a.status == "CANCELLED") throw Conflict("appointment_closed", "This appointment was cancelled")
        val orderId = UUID.randomUUID()
        val o = orders.save(actor, orderId, OrderInput(
            service = "TAKEAWAY", customerName = a.customerName,
            note = listOfNotNull("${a.serviceName} with ${a.staffName}", a.note).joinToString(" · "),
            lines = listOf(LineInput(UUID.randomUUID(), a.productId, 1)),
        ))
        jdbc.sql("UPDATE pos_appointment SET status = 'DONE', order_id = ? WHERE id = ?").args(orderId, id).update()
        audit.log(actor, "APPOINTMENT_DONE", "appointment", id.toString(), mapOf("order" to o.number))
        return o
    }

    // ------------------------------------------------------------------ customer app

    /** Free start times on [date] for [productId], every slot length, within opening hours, for each bookable staff member. */
    fun slots(merchantId: UUID, productId: UUID, date: LocalDate, staffId: UUID?): List<Slot> {
        val s = catalog.settings(merchantId)
        val service = service(merchantId, productId)
        val hours = s.openingHours[date.dayOfWeek.value.toString()] ?: return emptyList()
        if (hours.size != 2) return emptyList()
        val open = ZonedDateTime.of(date, LocalTime.parse(hours[0]), CAIRO)
        val closeTime = LocalTime.parse(hours[1])
        val close = if (closeTime.isAfter(LocalTime.parse(hours[0]))) ZonedDateTime.of(date, closeTime, CAIRO) else date.plusDays(1).atStartOfDay(CAIRO)
        val staff = access.list(merchantId).filter { it.active && it.bookable && (staffId == null || it.id == staffId) }
        if (staff.isEmpty()) return emptyList()
        val busy = jdbc.sql(
            """SELECT staff_id, starts_at, ends_at FROM pos_appointment WHERE merchant_id = ? AND status IN ('BOOKED', 'ARRIVED')
               AND starts_at < ? AND ends_at > ?""",
        ).args(merchantId, Timestamp.from(close.toInstant()), Timestamp.from(open.toInstant()))
            .query { rs, _ -> Triple(rs.getObject(1, UUID::class.java), rs.getTimestamp(2).toInstant(), rs.getTimestamp(3).toInstant()) }.list()
        val now = clock.instant().plusSeconds(15 * 60) // no bookings starting in the next 15 minutes
        val out = mutableListOf<Slot>()
        var t = open
        val length = service.durationMinutes!!.toLong()
        while (!t.plusMinutes(length).isAfter(close)) {
            val start = t.toInstant(); val end = t.plusMinutes(length).toInstant()
            if (start.isAfter(now)) {
                val free = staff.filter { st -> busy.none { it.first == st.id && it.second.isBefore(end) && it.third.isAfter(start) } }
                if (free.isNotEmpty()) out += Slot(start, free.map { mapOf("id" to it.id, "name" to it.name) })
            }
            t = t.plusMinutes(s.slotMinutes.toLong())
        }
        return out
    }

    @Transactional
    fun book(customer: User, b: BookingBody): Appointment {
        query("a.id = ?", listOf(b.id)).firstOrNull()?.let { if (it.customerId == customer.id) return it else throw Conflict("appointment_exists", "That id is used") }
        val m = merchants.findByCode(b.merchantCode) ?: throw NotFound("Shop")
        val s = catalog.settings(m.id)
        if (!s.onlineOrdering || !s.useAppointments) throw Unprocessable("booking_off", "This shop does not take bookings in the app")
        val free = slots(m.id, b.productId, b.startsAt.atZone(CAIRO).toLocalDate(), b.staffId).firstOrNull { it.startsAt == b.startsAt }
            ?: throw Conflict("slot_taken", "That time is no longer free. Choose another")
        val staffId = b.staffId ?: free.staff.first()["id"] as UUID
        val service = service(m.id, b.productId)
        val ends = b.startsAt.plusSeconds(service.durationMinutes!! * 60L)
        lockFree(m.id, staffId, b.startsAt, ends, null)
        insert(b.id, m.id, staffId, service.id, customer.id, customer.fullName, customer.phone, b.startsAt, ends, "ONLINE", b.note)
        audit.log(null, "APPOINTMENT_BOOKED", "appointment", b.id.toString(), mapOf("service" to service.name, "at" to b.startsAt.toString(), "channel" to "ONLINE"), m.id)
        notice(m.id, b.id)
        return query("a.id = ?", listOf(b.id)).first()
    }

    fun customerBookings(customerId: UUID, limit: Int): List<Appointment> =
        query("a.customer_id = ?", listOf(customerId), limit.coerceIn(1, 100))

    @Transactional
    fun cancelByCustomer(customerId: UUID, id: UUID): Appointment {
        val a = query("a.id = ? AND a.customer_id = ?", listOf(id, customerId)).firstOrNull() ?: throw NotFound("Booking")
        val merchantId = jdbc.sql("SELECT merchant_id FROM pos_appointment WHERE id = ?").param(id).query(UUID::class.java).single()!!
        lock(merchantId, id)
        if (a.status != "BOOKED") throw Conflict("appointment_closed", "This booking is ${a.status.lowercase()}")
        if (!a.startsAt.isAfter(clock.instant())) throw Conflict("appointment_started", "This booking has already started")
        jdbc.sql("UPDATE pos_appointment SET status = 'CANCELLED' WHERE id = ?").param(id).update()
        audit.log(null, "APPOINTMENT_CANCELLED", "appointment", id.toString(), mapOf("by" to "customer"), merchantId)
        notice(merchantId, id)
        return query("a.id = ?", listOf(id)).first()
    }

    // ------------------------------------------------------------------ helpers

    private fun service(merchantId: UUID, productId: UUID): Product {
        val p = catalog.product(merchantId, productId)?.takeIf { !it.archived } ?: throw NotFound("Service")
        if (p.kind != "SERVICE" || p.durationMinutes == null) throw BadRequest("not_a_service", "${p.name} is not a service that can be booked")
        if (!p.available) throw Unprocessable("product_unavailable", "${p.name} is not available now")
        return p
    }

    /** Locks the staff member's calendar, then refuses a time that overlaps another live appointment. */
    private fun lockFree(merchantId: UUID, staffId: UUID, start: Instant, end: Instant, except: UUID?) {
        val st = jdbc.sql("SELECT bookable, active FROM pos_staff WHERE id = ? AND merchant_id = ? FOR UPDATE").args(staffId, merchantId)
            .query { rs, _ -> rs.getBoolean(1) && rs.getBoolean(2) }.optional().orElseThrow { NotFound("Staff member") }
        if (!st) throw BadRequest("not_bookable", "This staff member does not take appointments")
        val clash = jdbc.sql(
            """SELECT COUNT(*) FROM pos_appointment WHERE staff_id = ? AND status IN ('BOOKED', 'ARRIVED') AND starts_at < ? AND ends_at > ?
               AND (CAST(? AS UUID) IS NULL OR id <> ?)""",
        ).args(staffId, Timestamp.from(end), Timestamp.from(start), except, except).query(Int::class.java).single()!!
        if (clash > 0) throw Conflict("slot_taken", "That time overlaps another appointment")
    }

    private fun insert(id: UUID, merchantId: UUID, staffId: UUID, productId: UUID, customerId: UUID?, name: String?, phone: String?,
                       start: Instant, end: Instant, channel: String, note: String?) {
        jdbc.sql(
            """INSERT INTO pos_appointment (id, merchant_id, staff_id, product_id, customer_id, customer_name, customer_phone, starts_at, ends_at,
                   status, channel, note) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'BOOKED', ?, ?)""",
        ).args(id, merchantId, staffId, productId, customerId, name?.take(120), phone?.take(20), Timestamp.from(start), Timestamp.from(end),
            channel, note?.take(300)).update()
    }

    private fun lock(merchantId: UUID, id: UUID): Appointment {
        jdbc.sql("SELECT id FROM pos_appointment WHERE id = ? AND merchant_id = ? FOR UPDATE").args(id, merchantId).query(UUID::class.java)
            .optional().orElseThrow { NotFound("Appointment") }
        return get(merchantId, id)
    }

    private fun notice(merchantId: UUID, id: UUID) = events.publishEvent(PosNotice(merchantId, "appointments", mapOf("appointmentId" to id)))

    private fun query(where: String, args: List<Any>, limit: Int = 500): List<Appointment> =
        jdbc.sql(
            """SELECT a.id, a.staff_id, s.name, a.product_id, p.name, p.price, a.customer_id, a.customer_name, a.customer_phone,
                      a.starts_at, a.ends_at, a.status, a.channel, a.note, a.order_id, m.name, m.static_qr_code
               FROM pos_appointment a JOIN pos_staff s ON s.id = a.staff_id JOIN pos_product p ON p.id = a.product_id
               JOIN merchant m ON m.id = a.merchant_id
               WHERE $where ORDER BY a.starts_at LIMIT $limit""",
        ).params(args).query { rs, _ ->
            Appointment(
                rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getString(3), rs.getObject(4, UUID::class.java),
                rs.getString(5), rs.getLong(6), rs.getObject(7, UUID::class.java), rs.getString(8), rs.getString(9),
                rs.getTimestamp(10).toInstant(), rs.getTimestamp(11).toInstant(), rs.getString(12), rs.getString(13), rs.getString(14),
                rs.getObject(15, UUID::class.java), rs.getString(16), rs.getString(17),
            )
        }.list()
}
