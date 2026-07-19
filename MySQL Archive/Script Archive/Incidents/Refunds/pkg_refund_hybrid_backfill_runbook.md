# Hybrid Incident Refund Backfill Runbook

## Files
- `pkg_refund_hybrid_backfill_setup.sql`
- `pkg_refund_BackfillHybridIncidentRefunds.sql`
- `pkg_refund_ValidateHybridIncidentRefundBackfill.sql`
- `pkg_refund_hybrid_backfill_cleanup.sql`

## Suggested Order
1. Run `pkg_refund_hybrid_backfill_setup.sql`
2. Run `pkg_refund_BackfillHybridIncidentRefundBackfill.sql`
3. Run `pkg_refund_ValidateHybridIncidentRefundBackfill.sql`
4. Run `pkg_refund_hybrid_backfill_cleanup.sql`

## First Dry Run
```sql
CALL `pkg_refund_BackfillHybridIncidentRefunds`(3585, 250, 1);
```

## Validate Latest Batch
```sql
SET @refund_hybrid_backfill_batch_id := (
    SELECT MAX(`backfill_batch_id`)
    FROM `refund_hybrid_backfill_batch`
);

CALL `pkg_refund_ValidateHybridIncidentRefundBackfill`(@refund_hybrid_backfill_batch_id);
```

## First Real Batch
```sql
CALL `pkg_refund_BackfillHybridIncidentRefunds`(250, 250, 0);
```

## Validate Again
```sql
SET @refund_hybrid_backfill_batch_id := (
    SELECT MAX(`backfill_batch_id`)
    FROM `refund_hybrid_backfill_batch`
);

CALL `pkg_refund_ValidateHybridIncidentRefundBackfill`(@refund_hybrid_backfill_batch_id);
```

## Cleanup Examples
```sql
CALL `pkg_refund_CleanupHybridIncidentRefundBackfillMetadata`('DRY_RUN_ONLY', 30);
CALL `pkg_refund_CleanupHybridIncidentRefundBackfillMetadata`('COMPLETED_ONLY', 60);
CALL `pkg_refund_CleanupHybridIncidentRefundBackfillMetadata`('FAILED_METADATA_ONLY', 30);
```

## Operational Notes
- Start with dry runs until the staged path distribution and planned refund counts look reasonable.
- Start real execution at `250` and increase only after validation shows no unexpected failures.
- New refunds remain `Pending` by design. This package does not auto-review or auto-pay refunds.
- The backfill uses the live refund trigger and `pkg_refund_RequestRefundForIncident`; it does not bypass business rules.
