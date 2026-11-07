-- A single sale, purchase, or stock adjustment may legitimately create
-- multiple stock movement rows. Idempotency is enforced by sync_operations
-- under an advisory lock; each movement itself is uniquely identified by its
-- primary-key UUID. A pharmacy+operation unique constraint incorrectly
-- rejected multi-batch transactions.
alter table public.stock_movements
  drop constraint if exists stock_movements_pharmacy_id_operation_id_key;
