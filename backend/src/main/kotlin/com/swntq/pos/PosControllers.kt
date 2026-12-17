package com.swntq.pos

import com.swntq.common.BadRequest
import com.swntq.common.NotFound
import com.swntq.common.args
import com.swntq.identity.UserRepository
import com.swntq.identity.caller
import com.swntq.merchant.MerchantService
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.PutMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestHeader
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RestController
import java.sql.Date
import java.time.Clock
import java.time.LocalDate
import java.util.UUID

data class StaffBody(val name: String? = null, val role: StaffRole? = null, val pin: String? = null, val active: Boolean? = null, val bookable: Boolean? = null)
data class UnlockBody(val staffId: UUID, val pin: String)
data class AvailabilityBody(val available: Boolean)
data class TicketStatusBody(val status: String)

/** Merchant point of sale and back office. Header X-Staff-Token: the staff member signed in on the device (optional). */
@RestController
@RequestMapping("/v1/pos")
class PosController(
    private val access: PosAccess,
    private val audit: PosAudit,
    private val catalog: CatalogService,
    private val orders: OrderService,
    private val sessions: SessionService,
    private val reports: ReportService,
    private val samples: SampleService,
    private val stock: StockService,
    private val appointments: AppointmentService,
) {
    private fun actor(jwt: Jwt, token: String?) = access.actor(jwt.caller().userId, token)

    // ---- who is signed in
    @GetMapping("/me")
    fun me(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?): Map<String, Any?> {
        val a = actor(jwt, t)
        return mapOf("staff" to a.staff, "merchant" to mapOf("id" to a.merchant.id, "name" to a.merchant.name, "category" to a.merchant.category),
            "settings" to catalog.settings(a.merchantId), "session" to sessions.current(a))
    }

    // ---- staff (ID-07)
    @GetMapping("/staff")
    fun staff(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?) = access.list(actor(jwt, t).merchantId)

    @PostMapping("/staff")
    fun addStaff(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestBody b: StaffBody) =
        access.create(actor(jwt, t), b.name ?: throw BadRequest("invalid_name", "Enter a name"), b.role ?: StaffRole.CASHIER,
            b.pin ?: if (b.bookable == true) null else throw BadRequest("weak_pin", "Set a PIN"), b.bookable ?: false)

    @PutMapping("/staff/{id}")
    fun updateStaff(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: StaffBody) =
        access.update(actor(jwt, t), id, b.name, b.role, b.pin, b.active, b.bookable)

    @PostMapping("/staff/unlock")
    fun unlock(@AuthenticationPrincipal jwt: Jwt, @RequestBody b: UnlockBody): Map<String, Any?> {
        val a = actor(jwt, null)
        val (token, s) = access.unlock(a.merchantId, b.staffId, b.pin)
        audit.log(PosActor(a.merchant, s), "STAFF_SIGNED_IN", "staff", s.id.toString())
        return mapOf("token" to token, "staff" to s)
    }

    // ---- settings
    @GetMapping("/settings")
    fun settings(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?) = catalog.settings(actor(jwt, t).merchantId)

    @PutMapping("/settings")
    fun saveSettings(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestBody b: PosSettings) =
        catalog.saveSettings(actor(jwt, t), b)

    // ---- menu
    @GetMapping("/menu")
    fun menu(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestParam(defaultValue = "false") archived: Boolean) =
        catalog.menu(actor(jwt, t).merchantId, includeArchived = archived)

    @PostMapping("/menu/sample")
    fun sample(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?) = samples.load(actor(jwt, t))

    /** A scanned barcode: the product, and for retail the size and colour it belongs to. */
    @GetMapping("/barcode/{code}")
    fun barcode(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable code: String): Map<String, Any?> {
        val (p, v) = catalog.byBarcode(actor(jwt, t).merchantId, code) ?: throw NotFound("Barcode")
        return mapOf("product" to p, "variantKey" to v?.key)
    }

    // ---- stock
    @GetMapping("/stock")
    fun stockList(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?) = stock.items(actor(jwt, t).merchantId)

    @GetMapping("/stock/alerts")
    fun stockAlerts(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?) = stock.alerts(actor(jwt, t).merchantId)

    @GetMapping("/stock/moves")
    fun stockMoves(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?,
                   @RequestParam(required = false) productId: UUID?, @RequestParam(defaultValue = "100") limit: Int) =
        stock.moves(actor(jwt, t).merchantId, productId, limit)

    @PostMapping("/stock/receive")
    fun receive(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestBody b: ReceiveBody) =
        stock.receive(actor(jwt, t), b)

    @PostMapping("/stock/adjust")
    fun adjust(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestBody b: AdjustBody) =
        stock.adjust(actor(jwt, t), b)

    // ---- appointments
    @GetMapping("/appointments")
    fun appointmentList(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?,
                        @RequestParam date: LocalDate, @RequestParam(defaultValue = "1") days: Int) =
        appointments.list(actor(jwt, t).merchantId, date, days)

    @PostMapping("/appointments")
    fun book(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestBody b: AppointmentBody) =
        appointments.create(actor(jwt, t), b)

    @PostMapping("/appointments/{id}/status")
    fun appointmentStatus(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID,
                          @RequestBody b: AppointmentStatusBody) = appointments.setStatus(actor(jwt, t), id, b.status)

    @PostMapping("/appointments/{id}/checkout")
    fun checkout(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID) =
        appointments.checkout(actor(jwt, t), id)

    @GetMapping("/credits/{code}")
    fun credit(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable code: String) =
        orders.credit(actor(jwt, t).merchantId, code)

    @PostMapping("/categories")
    fun addCategory(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestBody b: CategoryBody) =
        catalog.saveCategory(actor(jwt, t), null, b)

    @PutMapping("/categories/{id}")
    fun saveCategory(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: CategoryBody) =
        catalog.saveCategory(actor(jwt, t), id, b)

    @PostMapping("/products")
    fun addProduct(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestBody b: ProductBody) =
        catalog.saveProduct(actor(jwt, t), null, b)

    @PutMapping("/products/{id}")
    fun saveProduct(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: ProductBody) =
        catalog.saveProduct(actor(jwt, t), id, b)

    @PostMapping("/products/{id}/availability")
    fun availability(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: AvailabilityBody) =
        catalog.setAvailable(actor(jwt, t), id, b.available)

    // ---- floors and tables
    @GetMapping("/floors")
    fun floors(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?) = catalog.floors(actor(jwt, t).merchantId)

    @PostMapping("/floors")
    fun addFloor(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestBody b: FloorBody) =
        catalog.saveFloor(actor(jwt, t), null, b)

    @PutMapping("/floors/{id}")
    fun saveFloor(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: FloorBody,
                  @RequestParam(defaultValue = "true") active: Boolean) = catalog.saveFloor(actor(jwt, t), id, b, active)

    @PostMapping("/tables")
    fun addTable(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestBody b: TableBody) =
        catalog.saveTable(actor(jwt, t), null, b)

    @PutMapping("/tables/{id}")
    fun saveTable(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: TableBody) =
        catalog.saveTable(actor(jwt, t), id, b)

    // ---- cashier sessions
    @GetMapping("/sessions/current")
    fun currentSession(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?) =
        mapOf("session" to sessions.current(actor(jwt, t)))

    @GetMapping("/sessions")
    fun sessionList(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestParam(defaultValue = "50") limit: Int) =
        sessions.list(actor(jwt, t), limit)

    @PostMapping("/sessions")
    fun openSession(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestBody b: OpenSessionBody) =
        sessions.open(actor(jwt, t), b)

    @GetMapping("/sessions/{id}/report")
    fun sessionReport(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID) =
        sessions.report(actor(jwt, t), id)

    @PostMapping("/sessions/{id}/cash")
    fun cashMove(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: CashMoveBody) =
        sessions.move(actor(jwt, t), id, b)

    @PostMapping("/sessions/{id}/close")
    fun closeSession(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: CloseSessionBody) =
        sessions.close(actor(jwt, t), id, b)

    // ---- orders
    @GetMapping("/orders")
    fun orderList(
        @AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?,
        @RequestParam(required = false) status: String?, @RequestParam(required = false) date: LocalDate?, @RequestParam(defaultValue = "100") limit: Int,
    ) = orders.list(actor(jwt, t).merchantId, status, date, limit)

    @GetMapping("/orders/{id}")
    fun order(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID) =
        orders.get(actor(jwt, t).merchantId, id)

    @PutMapping("/orders/{id}")
    fun saveOrder(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: OrderInput) =
        orders.save(actor(jwt, t), id, b)

    @PostMapping("/orders/{id}/send")
    fun send(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID) =
        orders.sendToKitchen(actor(jwt, t), id)

    @PostMapping("/orders/{id}/transfer")
    fun transfer(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: TransferBody) =
        orders.transfer(actor(jwt, t), id, b.tableId)

    @PostMapping("/orders/{id}/split")
    fun split(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: SplitBody) =
        orders.split(actor(jwt, t), id, b)

    @PostMapping("/orders/{id}/cancel")
    fun cancel(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: ReasonBody) =
        orders.cancel(actor(jwt, t), id, b)

    @PostMapping("/orders/{id}/payments")
    fun payCash(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: CashPaymentBody) =
        orders.payCash(actor(jwt, t), id, b)

    @PostMapping("/orders/{id}/credit")
    fun payCredit(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: CreditPaymentBody) =
        orders.payCredit(actor(jwt, t), id, b)

    @PostMapping("/orders/{id}/qr")
    fun qr(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: QrBody) =
        orders.requestQr(actor(jwt, t), id, b)

    @PostMapping("/orders/{id}/refunds")
    fun refund(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: RefundBody) =
        orders.refund(actor(jwt, t), id, b)

    @PostMapping("/orders/{id}/accept")
    fun accept(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID) =
        orders.accept(actor(jwt, t), id)

    @PostMapping("/orders/{id}/reject")
    fun reject(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable id: UUID, @RequestBody b: ReasonBody) =
        orders.reject(actor(jwt, t), id, b.reason)

    // ---- kitchen
    @GetMapping("/kitchen")
    fun kitchen(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @RequestParam(required = false) station: String?) =
        orders.kitchen(actor(jwt, t).merchantId, station)

    @PostMapping("/kitchen/{ticketId}")
    fun ticket(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?, @PathVariable ticketId: UUID, @RequestBody b: TicketStatusBody) =
        orders.setTicketStatus(actor(jwt, t), ticketId, b.status)

    // ---- reports and audit
    @GetMapping("/reports/sales")
    fun sales(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?,
              @RequestParam from: LocalDate, @RequestParam to: LocalDate) = reports.sales(actor(jwt, t), from, to)

    @GetMapping("/audit")
    fun auditLog(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?,
                 @RequestParam(defaultValue = "100") limit: Int, @RequestParam(required = false) before: Long?): List<Map<String, Any?>> {
        val a = actor(jwt, t); access.require(a, StaffRole.MANAGER)
        return audit.list(a.merchantId, limit, before)
    }

    @GetMapping("/audit/verify")
    fun auditVerify(@AuthenticationPrincipal jwt: Jwt, @RequestHeader("X-Staff-Token", required = false) t: String?): Map<String, Any?> {
        val a = actor(jwt, t); access.require(a, StaffRole.MANAGER)
        return audit.verify(a.merchantId)
    }
}

// ---------------------------------------------------------------------------------------------- reports

@Service
class ReportService(private val jdbc: JdbcClient, private val access: PosAccess) {
    /** Sales between two business dates: totals, by day, by payment method, by product, by category, by staff. */
    fun sales(actor: PosActor, from: LocalDate, to: LocalDate): Map<String, Any?> {
        access.require(actor, StaffRole.MANAGER)
        if (to.isBefore(from) || from.plusDays(366).isBefore(to)) throw BadRequest("invalid_range", "Choose up to one year")
        val p = listOf(actor.merchantId, Date.valueOf(from), Date.valueOf(to))
        val where = "o.merchant_id = ? AND o.status = 'PAID' AND o.business_date BETWEEN ? AND ?"
        val totals = jdbc.sql(
            """SELECT COUNT(*), COALESCE(SUM(o.subtotal), 0), COALESCE(SUM(o.discount), 0), COALESCE(SUM(o.service_charge), 0),
                      COALESCE(SUM(o.tax), 0), COALESCE(SUM(o.total), 0), COALESCE(SUM(o.refunded), 0) FROM pos_order o WHERE $where""",
        ).params(p).query { rs, _ ->
            mapOf("orders" to rs.getLong(1), "subtotal" to rs.getLong(2), "discounts" to rs.getLong(3), "serviceCharge" to rs.getLong(4),
                "tax" to rs.getLong(5), "total" to rs.getLong(6), "refunded" to rs.getLong(7), "net" to rs.getLong(6) - rs.getLong(7))
        }.single()
        val byDay = jdbc.sql("SELECT o.business_date, COUNT(*), SUM(o.total) FROM pos_order o WHERE $where GROUP BY 1 ORDER BY 1").params(p)
            .query { rs, _ -> mapOf("date" to rs.getDate(1).toLocalDate(), "orders" to rs.getLong(2), "total" to rs.getLong(3)) }.list()
        val byMethod = jdbc.sql(
            "SELECT pp.method, COUNT(*), SUM(pp.amount) FROM pos_payment pp JOIN pos_order o ON o.id = pp.order_id WHERE $where GROUP BY 1",
        ).params(p).query { rs, _ -> mapOf("method" to rs.getString(1), "count" to rs.getLong(2), "amount" to rs.getLong(3)) }.list()
        val byProduct = jdbc.sql(
            """SELECT pr.name, c.name, SUM(l.qty), SUM(l.total) FROM pos_order_line l JOIN pos_order o ON o.id = l.order_id
               JOIN pos_product pr ON pr.id = l.product_id LEFT JOIN pos_category c ON c.id = pr.category_id
               WHERE $where AND NOT l.voided GROUP BY pr.name, c.name ORDER BY SUM(l.total) DESC LIMIT 50""",
        ).params(p).query { rs, _ -> mapOf("name" to rs.getString(1), "category" to rs.getString(2), "qty" to rs.getLong(3), "total" to rs.getLong(4)) }.list()
        val byChannel = jdbc.sql("SELECT o.channel, o.service, COUNT(*), SUM(o.total) FROM pos_order o WHERE $where GROUP BY 1, 2").params(p)
            .query { rs, _ -> mapOf("channel" to rs.getString(1), "service" to rs.getString(2), "orders" to rs.getLong(3), "total" to rs.getLong(4)) }.list()
        val byStaff = jdbc.sql(
            "SELECT COALESCE(s.name, 'Online'), COUNT(*), SUM(o.total) FROM pos_order o LEFT JOIN pos_staff s ON s.id = o.staff_id WHERE $where GROUP BY 1 ORDER BY 3 DESC",
        ).params(p).query { rs, _ -> mapOf("name" to rs.getString(1), "orders" to rs.getLong(2), "total" to rs.getLong(3)) }.list()
        return mapOf("from" to from, "to" to to, "totals" to totals, "byDay" to byDay, "byMethod" to byMethod, "byProduct" to byProduct,
            "byChannel" to byChannel, "byStaff" to byStaff)
    }
}

// ---------------------------------------------------------------------------------------------- customer ordering

data class PlaceOrderBody(val id: UUID, val merchantCode: String? = null, val tableQr: String? = null, val note: String? = null, val lines: List<LineInput>)

/** The customer app: shops that take orders, their menus, table QR codes, and the customer's orders. */
@RestController
class ShopController(
    private val jdbc: JdbcClient,
    private val catalog: CatalogService,
    private val orders: OrderService,
    private val merchants: MerchantService,
    private val users: UserRepository,
    private val appointments: AppointmentService,
    private val clock: Clock,
) {
    @GetMapping("/v1/shops")
    fun shops(): List<Map<String, Any?>> =
        jdbc.sql(
            """SELECT m.id, m.name, s.business_type, m.static_qr_code, s.use_appointments FROM merchant m JOIN pos_settings s ON s.merchant_id = m.id
               WHERE s.online_ordering ORDER BY m.name LIMIT 200""",
        ).query { rs, _ ->
            val id = rs.getObject(1, UUID::class.java)
            mapOf("id" to id, "name" to rs.getString(2), "category" to rs.getString(3), "code" to rs.getString(4),
                "open" to catalog.settings(id).isOpen(clock.instant()), "booking" to rs.getBoolean(5))
        }.list()

    @GetMapping("/v1/shops/{code}")
    fun shop(@PathVariable code: String): Map<String, Any?> {
        val m = merchants.findByCode(code) ?: throw NotFound("Shop")
        val s = catalog.settings(m.id)
        if (!s.onlineOrdering) throw NotFound("Shop")
        return mapOf("id" to m.id, "name" to m.name, "category" to s.businessType, "code" to m.staticQrCode, "open" to s.isOpen(clock.instant()),
            "booking" to s.useAppointments, "slotMinutes" to s.slotMinutes, "useTables" to s.useTables,
            "openingHours" to s.openingHours, "pricesIncludeTax" to s.pricesIncludeTax, "taxBps" to s.taxBps, "serviceBps" to s.serviceBps,
            "menu" to catalog.menu(m.id, onlineOnly = true))
    }

    /** What a table's QR code (swntq://table/<code>) points to. */
    @PostMapping("/v1/shops/table")
    fun table(@RequestBody b: Map<String, String>): Map<String, Any?> {
        val code = (b["qr"] ?: "").trim().removePrefix("swntq://table/")
        val (merchantId, table) = catalog.tableByCode(code) ?: throw NotFound("Table")
        val m = merchants.find(merchantId)!!
        return mapOf("shopCode" to m.staticQrCode, "shopName" to m.name, "tableName" to table.name, "tableQr" to table.qr)
    }

    @PostMapping("/v1/orders")
    fun place(@AuthenticationPrincipal jwt: Jwt, @RequestBody b: PlaceOrderBody): Order {
        val me = users.find(jwt.caller().userId)!!
        val (merchantId, tableId) = if (b.tableQr != null) {
            val (mid, table) = catalog.tableByCode(b.tableQr.trim().removePrefix("swntq://table/")) ?: throw NotFound("Table")
            mid to table.id
        } else {
            (merchants.findByCode(b.merchantCode ?: "")?.id ?: throw NotFound("Shop")) to null
        }
        return orders.placeOnline(me.id, me.fullName, merchantId, b.id, OrderInput(lines = b.lines, note = b.note), tableId)
    }

    @GetMapping("/v1/orders")
    fun mine(@AuthenticationPrincipal jwt: Jwt, @RequestParam(defaultValue = "30") limit: Int) = orders.customerOrders(jwt.caller().userId, limit)

    @GetMapping("/v1/orders/{id}")
    fun one(@AuthenticationPrincipal jwt: Jwt, @PathVariable id: UUID) = orders.customerOrder(jwt.caller().userId, id)

    @PostMapping("/v1/orders/{id}/cancel")
    fun cancel(@AuthenticationPrincipal jwt: Jwt, @PathVariable id: UUID) = orders.cancelByCustomer(jwt.caller().userId, id)

    // ---- bookings (services)
    @GetMapping("/v1/shops/{code}/slots")
    fun slots(@PathVariable code: String, @RequestParam productId: UUID, @RequestParam date: LocalDate, @RequestParam(required = false) staffId: UUID?): List<Slot> {
        val m = merchants.findByCode(code) ?: throw NotFound("Shop")
        return appointments.slots(m.id, productId, date, staffId)
    }

    @PostMapping("/v1/bookings")
    fun bookVisit(@AuthenticationPrincipal jwt: Jwt, @RequestBody b: BookingBody) = appointments.book(users.find(jwt.caller().userId)!!, b)

    @GetMapping("/v1/bookings")
    fun bookings(@AuthenticationPrincipal jwt: Jwt, @RequestParam(defaultValue = "30") limit: Int) = appointments.customerBookings(jwt.caller().userId, limit)

    @PostMapping("/v1/bookings/{id}/cancel")
    fun cancelBooking(@AuthenticationPrincipal jwt: Jwt, @PathVariable id: UUID) = appointments.cancelByCustomer(jwt.caller().userId, id)
}
