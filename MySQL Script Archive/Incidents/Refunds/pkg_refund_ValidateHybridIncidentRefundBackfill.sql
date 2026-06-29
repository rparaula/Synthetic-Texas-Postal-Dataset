USE `postal_bi_system`;

DROP PROCEDURE IF EXISTS `pkg_refund_ValidateHybridIncidentRefundBackfill`;
DELIMITER $$

CREATE PROCEDURE `pkg_refund_ValidateHybridIncidentRefundBackfill`(
    IN p_backfill_batch_id BIGINT
)
proc_validate: BEGIN
    DECLARE v_batch_exists INT DEFAULT 0;

    SELECT COUNT(*) INTO v_batch_exists
    FROM `refund_hybrid_backfill_batch`
    WHERE `backfill_batch_id` = p_backfill_batch_id;

    IF v_batch_exists = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'p_backfill_batch_id does not reference an existing refund_hybrid_backfill_batch row.';
    END IF;

    SELECT
        b.`backfill_batch_id`,
        b.`batch_uuid`,
        b.`batch_status`,
        b.`dry_run_flag`,
        b.`requested_refund_count`,
        b.`requested_batch_size`,
        b.`planned_stage_count`,
        b.`planned_refund_count`,
        b.`applied_refund_count`,
        b.`skipped_count`,
        b.`failed_count`,
        b.`current_total_incidents_before`,
        b.`current_total_incidents_after`,
        b.`current_total_refunds_before`,
        b.`current_total_refunds_after`,
        b.`started_at`,
        b.`completed_at`,
        b.`summary_message`
    FROM `refund_hybrid_backfill_batch` b
    WHERE b.`backfill_batch_id` = p_backfill_batch_id;

    SELECT
        s.`stage_status`,
        COUNT(*) AS `stage_row_count`
    FROM `refund_hybrid_backfill_stage` s
    WHERE s.`backfill_batch_id` = p_backfill_batch_id
    GROUP BY s.`stage_status`
    ORDER BY `stage_row_count` DESC, s.`stage_status`;

    SELECT
        s.`eligibility_path`,
        COUNT(*) AS `stage_row_count`
    FROM `refund_hybrid_backfill_stage` s
    WHERE s.`backfill_batch_id` = p_backfill_batch_id
    GROUP BY s.`eligibility_path`
    ORDER BY `stage_row_count` DESC, s.`eligibility_path`;

    SELECT
        MAX(b.`planned_refund_count`) AS `planned_refund_count`,
        MAX(b.`applied_refund_count`) AS `applied_refund_count`,
        COUNT(r.`refund_id`) AS `refund_rows_found_for_batch`
    FROM `refund_hybrid_backfill_batch` b
    LEFT JOIN `refund_hybrid_backfill_stage` s
        ON s.`backfill_batch_id` = b.`backfill_batch_id`
    LEFT JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    WHERE b.`backfill_batch_id` = p_backfill_batch_id;

    SELECT
        s.`stage_id`,
        s.`incident_id`,
        HEX(s.`package_id`) AS `package_id_hex`,
        s.`generated_refund_id`,
        r.`refund_status`,
        r.`refund_amount`,
        r.`refund_reason`
    FROM `refund_hybrid_backfill_stage` s
    JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    WHERE s.`backfill_batch_id` = p_backfill_batch_id
    ORDER BY s.`stage_sequence`, s.`stage_id`;

    SELECT
        SUM(CASE WHEN r.`incident_id` IS NULL THEN 1 ELSE 0 END) AS `refunds_with_missing_incident`,
        SUM(CASE WHEN r.`package_id` IS NULL THEN 1 ELSE 0 END) AS `refunds_with_missing_package`,
        SUM(CASE WHEN i.`package_id` IS NOT NULL AND NOT (r.`package_id` <=> i.`package_id`) THEN 1 ELSE 0 END) AS `refunds_with_package_incident_mismatch`,
        SUM(
            CASE
                WHEN r.`refund_id` IS NOT NULL
                     AND NOT (
                        COALESCE(ps.`is_final_status`, 0) = 1
                        OR (
                            it.`type_name` = 'Lost Package'
                            AND COALESCE(ist.`is_closed_status`, 0) = 0
                            AND isev.`severity_name` IN ('High', 'Critical')
                        )
                     )
                THEN 1
                ELSE 0
            END
        ) AS `refunds_failing_trigger_eligibility_check`,
        SUM(CASE WHEN s.`refund_amount` IS NULL THEN 1 ELSE 0 END) AS `staged_rows_with_null_refund_amount`,
        SUM(CASE WHEN COALESCE(s.`refund_amount`, 0) <= 0 THEN 1 ELSE 0 END) AS `staged_rows_with_non_positive_refund_amount`,
        SUM(
            CASE
                WHEN s.`eligibility_path` = 'SEVERE_OPEN_LOST_EXCEPTION'
                     AND COALESCE(ist.`is_closed_status`, 0) = 1
                THEN 1
                ELSE 0
            END
        ) AS `lost_exception_rows_that_are_closed`,
        SUM(
            CASE
                WHEN s.`eligibility_path` = 'FINAL_PACKAGE_STATUS'
                     AND r.`refund_id` IS NOT NULL
                     AND COALESCE(ps.`is_final_status`, 0) <> 1
                THEN 1
                ELSE 0
            END
        ) AS `final_path_rows_without_final_package_status`
    FROM `refund_hybrid_backfill_stage` s
    LEFT JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    LEFT JOIN `incident` i
        ON i.`incident_id` = s.`incident_id`
    LEFT JOIN `incident_type` it
        ON it.`incident_type_id` = i.`incident_type_id`
    LEFT JOIN `incident_status` ist
        ON ist.`incident_status_id` = i.`incident_status_id`
    LEFT JOIN `incident_severity` isev
        ON isev.`incident_severity_id` = i.`incident_severity_id`
    LEFT JOIN `package` p
        ON p.`package_id` = s.`package_id`
    LEFT JOIN `package_status` ps
        ON ps.`package_status_id` = p.`package_status_id`
    WHERE s.`backfill_batch_id` = p_backfill_batch_id;

    SELECT
        HEX(s.`package_id`) AS `package_id_hex`,
        COUNT(*) AS `refund_count_for_package`
    FROM `refund_hybrid_backfill_stage` s
    JOIN `refunds` r
        ON r.`package_id` = s.`package_id`
    WHERE s.`backfill_batch_id` = p_backfill_batch_id
    GROUP BY s.`package_id`
    HAVING COUNT(*) > 1
    ORDER BY `refund_count_for_package` DESC, `package_id_hex`;

    SELECT
        ps.`status_name` AS `final_package_status`,
        COUNT(*) AS `refund_count`
    FROM `refund_hybrid_backfill_stage` s
    JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    JOIN `package` p
        ON p.`package_id` = r.`package_id`
    JOIN `package_status` ps
        ON ps.`package_status_id` = p.`package_status_id`
    WHERE s.`backfill_batch_id` = p_backfill_batch_id
    GROUP BY ps.`status_name`
    ORDER BY `refund_count` DESC, ps.`status_name`;

    SELECT
        it.`type_name` AS `incident_type`,
        COUNT(*) AS `refund_count`
    FROM `refund_hybrid_backfill_stage` s
    JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    JOIN `incident` i
        ON i.`incident_id` = r.`incident_id`
    JOIN `incident_type` it
        ON it.`incident_type_id` = i.`incident_type_id`
    WHERE s.`backfill_batch_id` = p_backfill_batch_id
    GROUP BY it.`type_name`
    ORDER BY `refund_count` DESC, it.`type_name`;

    SELECT
        isev.`severity_name`,
        COUNT(*) AS `refund_count`
    FROM `refund_hybrid_backfill_stage` s
    JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    JOIN `incident` i
        ON i.`incident_id` = r.`incident_id`
    JOIN `incident_severity` isev
        ON isev.`incident_severity_id` = i.`incident_severity_id`
    WHERE s.`backfill_batch_id` = p_backfill_batch_id
    GROUP BY isev.`severity_name`
    ORDER BY `refund_count` DESC, isev.`severity_name`;

    SELECT
        ist.`status_name` AS `incident_status`,
        COUNT(*) AS `refund_count`
    FROM `refund_hybrid_backfill_stage` s
    JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    JOIN `incident` i
        ON i.`incident_id` = r.`incident_id`
    JOIN `incident_status` ist
        ON ist.`incident_status_id` = i.`incident_status_id`
    WHERE s.`backfill_batch_id` = p_backfill_batch_id
    GROUP BY ist.`status_name`
    ORDER BY `refund_count` DESC, ist.`status_name`;

    SELECT
        r.`refund_status`,
        COUNT(*) AS `refund_count`
    FROM `refund_hybrid_backfill_stage` s
    JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    WHERE s.`backfill_batch_id` = p_backfill_batch_id
    GROUP BY r.`refund_status`
    ORDER BY `refund_count` DESC, r.`refund_status`;

    SELECT
        MIN(r.`refund_amount`) AS `min_refund_amount`,
        ROUND(AVG(r.`refund_amount`), 2) AS `avg_refund_amount`,
        MAX(r.`refund_amount`) AS `max_refund_amount`
    FROM `refund_hybrid_backfill_stage` s
    JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    WHERE s.`backfill_batch_id` = p_backfill_batch_id;
END $$

DELIMITER ;
