USE `postal_bi_system`;

DROP PROCEDURE IF EXISTS `pkg_refund_CleanupHybridIncidentRefundBackfillMetadata`;
DELIMITER $$

CREATE PROCEDURE `pkg_refund_CleanupHybridIncidentRefundBackfillMetadata`(
    IN p_cleanup_mode VARCHAR(40),
    IN p_older_than_days INT
)
BEGIN
    DECLARE v_days INT DEFAULT 30;
    DECLARE v_mode VARCHAR(40) DEFAULT UPPER(COALESCE(p_cleanup_mode, 'DRY_RUN_ONLY'));

    SET v_days = CASE
        WHEN COALESCE(p_older_than_days, 0) <= 0 THEN 30
        ELSE p_older_than_days
    END;

    IF v_mode = 'DRY_RUN_ONLY' THEN
        DELETE s
        FROM `refund_hybrid_backfill_stage` s
        JOIN `refund_hybrid_backfill_batch` b
            ON b.`backfill_batch_id` = s.`backfill_batch_id`
        WHERE b.`dry_run_flag` = 1
          AND b.`created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;

        DELETE FROM `refund_hybrid_backfill_batch`
        WHERE `dry_run_flag` = 1
          AND `created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;
    ELSEIF v_mode = 'COMPLETED_ONLY' THEN
        DELETE s
        FROM `refund_hybrid_backfill_stage` s
        JOIN `refund_hybrid_backfill_batch` b
            ON b.`backfill_batch_id` = s.`backfill_batch_id`
        WHERE b.`batch_status` IN ('COMPLETED', 'COMPLETED_WITH_ERRORS')
          AND b.`created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;

        DELETE FROM `refund_hybrid_backfill_batch`
        WHERE `batch_status` IN ('COMPLETED', 'COMPLETED_WITH_ERRORS')
          AND `created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;
    ELSEIF v_mode = 'FAILED_METADATA_ONLY' THEN
        DELETE s
        FROM `refund_hybrid_backfill_stage` s
        JOIN `refund_hybrid_backfill_batch` b
            ON b.`backfill_batch_id` = s.`backfill_batch_id`
        WHERE b.`batch_status` = 'FAILED'
          AND b.`created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;

        DELETE FROM `refund_hybrid_backfill_batch`
        WHERE `batch_status` = 'FAILED'
          AND `created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;
    ELSE
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'p_cleanup_mode must be DRY_RUN_ONLY, COMPLETED_ONLY, or FAILED_METADATA_ONLY.';
    END IF;
END $$

DELIMITER ;
