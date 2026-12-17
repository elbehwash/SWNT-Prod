package com.swntq.ledger

import com.swntq.common.args
import com.swntq.common.Unprocessable
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Propagation
import org.springframework.transaction.annotation.Transactional
import java.time.Instant
import java.util.UUID

enum class Side { DEBIT, CREDIT }

enum class OwnerType { CUSTOMER, MERCHANT, PLATFORM }

enum class AccountType(val normalSide: Side) {
    WALLET(Side.CREDIT),              // customer money we owe the customer
    MERCHANT_PENDING(Side.CREDIT),    // merchant money from today's payments, not yet settled
    MERCHANT_AVAILABLE(Side.CREDIT),  // merchant money settled and ready for payout
    EGYPT_POST_ACCOUNT(Side.DEBIT),   // SWNTQ's own account at Egypt Post: receives in-app debits, pays merchants
    EGYPT_POST_IN_TRANSIT(Side.DEBIT), // cash collected at post offices, due to SWNTQ's bank one working day later
    SWNTQ_BANK(Side.DEBIT),           // SWNTQ's bank account
    EGYPT_POST_FEES(Side.DEBIT),      // expense: fees SWNTQ pays Egypt Post
    SWNTQ_REVENUE(Side.CREDIT),       // merchant fees SWNTQ earns
    FEE_REVENUE(Side.CREDIT),         // retired (old 50/50 split model)
    EGYPT_POST_PAYABLE(Side.CREDIT),  // Egypt Post's share of SWNTQ's merchant fees, owed until paid (EGYPT_POST_FEE_SHARE)
}

object PlatformAccounts {
    val EGYPT_POST_ACCOUNT: UUID = UUID.fromString("00000000-0000-0000-0000-00000000f001")
    val SWNTQ_REVENUE: UUID = UUID.fromString("00000000-0000-0000-0000-00000000f003")
    val EGYPT_POST_IN_TRANSIT: UUID = UUID.fromString("00000000-0000-0000-0000-00000000f005")
    val SWNTQ_BANK: UUID = UUID.fromString("00000000-0000-0000-0000-00000000f006")
    val EGYPT_POST_FEES: UUID = UUID.fromString("00000000-0000-0000-0000-00000000f007")
    /** Egypt Post's share of SWNTQ's merchant fees, owed to Egypt Post until paid. */
    val EGYPT_POST_PAYABLE: UUID = UUID.fromString("00000000-0000-0000-0000-00000000f004")
}

data class Leg(val accountId: UUID, val side: Side, val amount: Long)

data class EntryRequest(
    val type: String,
    val idempotencyKey: String,
    val legs: List<Leg>,
    val reference: String? = null,
    val description: String? = null,
)

data class PostedEntry(val id: UUID, val replayed: Boolean)

data class StatementLine(
    val entryId: UUID,
    val type: String,
    val reference: String?,
    val description: String?,
    val side: Side,
    val amount: Long,
    val balanceAfter: Long?,
    val at: Instant,
)

class InsufficientFunds : Unprocessable("insufficient_funds", "Not enough balance")

/**
 * The only component allowed to move money. Every movement is one balanced, append-only journal entry.
 *
 * Concurrency: the accounts touched by an entry are locked in a fixed (id) order, which prevents deadlocks.
 * Hot platform accounts are "lazy": they are never locked and their balance is the sum of their postings.
 */
@Service
class LedgerService(private val jdbc: JdbcClient, private val replica: com.swntq.platform.ReadOnlyJdbc) {

    @Transactional(propagation = Propagation.REQUIRED)
    fun post(req: EntryRequest): PostedEntry {
        validate(req)

        val existing = jdbc.sql("SELECT id FROM journal_entry WHERE idempotency_key = ?")
            .param(req.idempotencyKey).query(UUID::class.java).optional().orElse(null)
        if (existing != null) return PostedEntry(existing, replayed = true)

        val ids = req.legs.map { it.accountId }.distinct().sorted()
        // Hot "lazy" platform accounts are read without a lock; all others are locked in id order.
        val lazyIds = jdbc.sql("SELECT id FROM ledger_account WHERE id = ANY(?) AND lazy_balance")
            .param(ids.toTypedArray()).query(UUID::class.java).list().filterNotNull().toSet()
        val locked = jdbc.sql(
            """SELECT id, normal_side, balance, allow_negative FROM ledger_account
               WHERE id = ANY(?) AND NOT lazy_balance ORDER BY id FOR UPDATE""",
        ).param(ids.filterNot { it in lazyIds }.toTypedArray()).query { rs, _ ->
            LockedAccount(
                rs.getObject("id", UUID::class.java), Side.valueOf(rs.getString("normal_side")),
                rs.getLong("balance"), rs.getBoolean("allow_negative"), lazy = false,
            )
        }.list()
        val accounts = (locked + lazyIds.map { LockedAccount(it, Side.DEBIT, 0, true, lazy = true) })
            .associateBy { it.id }
        require(accounts.size == ids.size) { "Unknown ledger account in ${req.legs}" }

        val entryId = UUID.randomUUID()
        jdbc.sql("INSERT INTO journal_entry (id, type, idempotency_key, reference, description) VALUES (?, ?, ?, ?, ?)")
            .args(entryId, req.type, req.idempotencyKey, req.reference, req.description).update()

        for (leg in req.legs) {
            val acc = accounts.getValue(leg.accountId)
            var balanceAfter: Long? = null
            if (!acc.lazy) {
                val delta = if (leg.side == acc.normalSide) leg.amount else -leg.amount
                acc.balance = Math.addExact(acc.balance, delta)
                if (acc.balance < 0 && !acc.allowNegative) throw InsufficientFunds()
                balanceAfter = acc.balance
            }
            jdbc.sql("INSERT INTO posting (entry_id, account_id, direction, amount, balance_after) VALUES (?, ?, ?, ?, ?)")
                .args(entryId, leg.accountId, leg.side.name, leg.amount, balanceAfter).update()
        }
        for (acc in accounts.values.filter { !it.lazy }) {
            jdbc.sql("UPDATE ledger_account SET balance = ?, version = version + 1 WHERE id = ?")
                .args(acc.balance, acc.id).update()
        }
        return PostedEntry(entryId, replayed = false)
    }

    fun ensureAccount(ownerType: OwnerType, ownerId: UUID, type: AccountType): UUID {
        jdbc.sql(
            """INSERT INTO ledger_account (id, owner_type, owner_id, type, normal_side)
               VALUES (?, ?, ?, ?, ?) ON CONFLICT DO NOTHING""",
        ).args(UUID.randomUUID(), ownerType.name, ownerId, type.name, type.normalSide.name).update()
        return accountId(ownerType, ownerId, type) ?: error("account not created")
    }

    fun accountId(ownerType: OwnerType, ownerId: UUID, type: AccountType): UUID? =
        jdbc.sql("SELECT id FROM ledger_account WHERE owner_type = ? AND owner_id = ? AND type = ?")
            .args(ownerType.name, ownerId, type.name).query(UUID::class.java).optional().orElse(null)

    fun balance(accountId: UUID): Long {
        val row = jdbc.sql("SELECT normal_side, balance, lazy_balance FROM ledger_account WHERE id = ?")
            .param(accountId).query { rs, _ -> Triple(Side.valueOf(rs.getString(1)), rs.getLong(2), rs.getBoolean(3)) }
            .single()
        if (!row.third) return row.second
        return jdbc.sql(
            """SELECT COALESCE(SUM(CASE WHEN direction = ? THEN amount ELSE -amount END), 0)
               FROM posting WHERE account_id = ?""",
        ).args(row.first.name, accountId).query(Long::class.java).single()!!
    }

    /** History is read from a replica: it never decides a payment, and it is the busiest read. */
    fun statement(accountId: UUID, limit: Int = 50, beforePostingId: Long? = null): List<StatementLine> =
        replica.client.sql(
            """SELECT p.entry_id, e.type, e.reference, e.description, p.direction, p.amount, p.balance_after, e.created_at
               FROM posting p JOIN journal_entry e ON e.id = p.entry_id
               WHERE p.account_id = ? AND (CAST(? AS BIGINT) IS NULL OR p.id < ?)
               ORDER BY p.id DESC LIMIT ?""",
        ).args(accountId, beforePostingId, beforePostingId, limit).query { rs, _ ->
            StatementLine(
                rs.getObject(1, UUID::class.java), rs.getString(2), rs.getString(3), rs.getString(4),
                Side.valueOf(rs.getString(5)), rs.getLong(6), rs.getObject(7) as Long?,
                rs.getTimestamp(8).toInstant(),
            )
        }.list()

    /** Accounting equation check: total debit-normal balances must equal total credit-normal balances. */
    fun trialBalance(): Pair<Long, Long> {
        val ids = jdbc.sql("SELECT id, normal_side FROM ledger_account")
            .query { rs, _ -> rs.getObject(1, UUID::class.java) to Side.valueOf(rs.getString(2)) }.list()
        var debit = 0L; var credit = 0L
        for ((id, side) in ids) { if (side == Side.DEBIT) debit += balance(id) else credit += balance(id) }
        return debit to credit
    }

    private fun validate(req: EntryRequest) {
        require(req.legs.size >= 2) { "An entry needs at least two legs" }
        require(req.legs.all { it.amount > 0 }) { "Leg amounts must be positive" }
        val debits = req.legs.filter { it.side == Side.DEBIT }.sumOf { it.amount }
        val credits = req.legs.filter { it.side == Side.CREDIT }.sumOf { it.amount }
        require(debits == credits) { "Unbalanced entry: debits $debits != credits $credits" }
    }

    private class LockedAccount(
        val id: UUID, val normalSide: Side, var balance: Long, val allowNegative: Boolean, val lazy: Boolean,
    )
}
