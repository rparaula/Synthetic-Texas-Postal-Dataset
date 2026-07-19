USE `postal_bi_system`;

DROP PROCEDURE IF EXISTS `pkg_refund_BackfillHybridIncidentRefunds`;
DELIMITER $$

CREATE PROCEDURE `pkg_refund_BackfillHybridIncidentRefunds`(
    IN p_target_refund_count INT,
    IN p_batch_size INT,
    IN p_dry_run TINYINT(1)
)
proc_main: BEGIN
    DECLARE v_backfill_batch_id BIGINT DEFAULT NULL;
    DECLARE v_batch_uuid CHAR(36) DEFAULT UUID();
    DECLARE v_target_refund_count INT DEFAULT 0;
    DECLARE v_effective_batch_size INT DEFAULT 0;
    DECLARE v_stage_limit INT DEFAULT 0;
    DECLARE v_total_incidents_before BIGINT DEFAULT 0;
    DECLARE v_total_refunds_before BIGINT DEFAULT 0;
    DECLARE v_total_candidates_before BIGINT DEFAULT 0;
    DECLARE v_total_incidents_after BIGINT DEFAULT 0;
    DECLARE v_total_refunds_after BIGINT DEFAULT 0;
    DECLARE v_planned_stage_count INT DEFAULT 0;
    DECLARE v_planned_refund_count INT DEFAULT 0;
    DECLARE v_skipped_count INT DEFAULT 0;
    DECLARE v_failed_count INT DEFAULT 0;
    DECLARE v_applied_refund_count INT DEFAULT 0;
    DECLARE v_stage_id BIGINT DEFAULT NULL;
    DECLARE v_incident_id INT DEFAULT NULL;
    DECLARE v_customer_id BINARY(16) DEFAULT NULL;
    DECLARE v_refund_amount DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_refund_reason VARCHAR(50) DEFAULT NULL;
    DECLARE v_generated_refund_id INT DEFAULT NULL;
    DECLARE v_done INT DEFAULT 0;
    DECLARE v_message_text VARCHAR(1000) DEFAULT NULL;
    DECLARE v_sqlstate CHAR(5) DEFAULT '45000';
    DECLARE v_mysql_errno INT DEFAULT 0;

    DECLARE v_ps_delivered_to_address INT DEFAULT NULL;
    DECLARE v_ps_delivered INT DEFAULT NULL;
    DECLARE v_ps_returned INT DEFAULT NULL;
    DECLARE v_ps_cancelled INT DEFAULT NULL;
    DECLARE v_ps_picked_up INT DEFAULT NULL;
    DECLARE v_ps_smartlocker_completed INT DEFAULT NULL;
    DECLARE v_is_open INT DEFAULT NULL;
    DECLARE v_is_investigating INT DEFAULT NULL;
    DECLARE v_is_resolved INT DEFAULT NULL;
    DECLARE v_is_closed INT DEFAULT NULL;
    DECLARE v_sev_high INT DEFAULT NULL;
    DECLARE v_sev_critical INT DEFAULT NULL;
    DECLARE v_it_lost INT DEFAULT NULL;
    DECLARE v_it_damaged INT DEFAULT NULL;
    DECLARE v_it_delayed INT DEFAULT NULL;
    DECLARE v_it_customer_complaint INT DEFAULT NULL;
    DECLARE v_it_tracking_error INT DEFAULT NULL;
    DECLARE v_it_facility_issue INT DEFAULT NULL;
    DECLARE v_it_other INT DEFAULT NULL;
    DECLARE v_it_cancelled INT DEFAULT NULL;
    DECLARE v_it_returned INT DEFAULT NULL;

    DECLARE refund_cursor CURSOR FOR
        SELECT
            s.`stage_id`,
            s.`incident_id`,
            s.`customer_id`,
            s.`refund_amount`,
            s.`selected_refund_reason`
        FROM `refund_hybrid_backfill_stage` s
        WHERE s.`backfill_batch_id` = v_backfill_batch_id
          AND s.`should_create_refund` = 1
          AND s.`stage_status` IN ('INCIDENT_UPDATED', 'PACKAGE_FINALIZED', 'PLANNED')
        ORDER BY s.`stage_sequence`, s.`stage_id`;

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1
            v_sqlstate = RETURNED_SQLSTATE,
            v_mysql_errno = MYSQL_ERRNO,
            v_message_text = MESSAGE_TEXT;

        IF v_backfill_batch_id IS NOT NULL THEN
            UPDATE `refund_hybrid_backfill_batch`
            SET `batch_status` = 'FAILED',
                `failed_count` = (
                    SELECT COUNT(*)
                    FROM `refund_hybrid_backfill_stage` s
                    WHERE s.`backfill_batch_id` = v_backfill_batch_id
                      AND s.`stage_status` = 'FAILED'
                ),
                `completed_at` = CURRENT_TIMESTAMP,
                `summary_message` = LEFT(
                    CONCAT(
                        'Hybrid refund backfill failed. SQLSTATE=',
                        COALESCE(v_sqlstate, 'UNKNOWN'),
                        ', errno=',
                        COALESCE(v_mysql_errno, 0),
                        ', message=',
                        COALESCE(v_message_text, 'Unknown SQL error.')
                    ),
                    1000
                )
            WHERE `backfill_batch_id` = v_backfill_batch_id;
        END IF;

        RESIGNAL;
    END;

    SET v_target_refund_count = GREATEST(COALESCE(p_target_refund_count, 0), 1);
    SET v_effective_batch_size = GREATEST(COALESCE(p_batch_size, 0), 1);
    SET v_stage_limit = LEAST(v_target_refund_count, v_effective_batch_size);

    SELECT COUNT(*) INTO v_total_incidents_before
    FROM `incident`;

    SELECT COUNT(*) INTO v_total_refunds_before
    FROM `refunds`;

    SELECT COUNT(*)
    INTO v_total_candidates_before
    FROM `incident` i
    JOIN `package` p
        ON p.`package_id` = i.`package_id`
    JOIN `shipping_cost` sc
        ON sc.`package_id` = p.`package_id`
    LEFT JOIN `refunds` r
        ON r.`package_id` = p.`package_id`
    WHERE r.`refund_id` IS NULL
      AND i.`package_id` IS NOT NULL
      AND i.`package_movement_id` IS NOT NULL
      AND sc.`actual_shipping_charge` > 0
      AND NOT EXISTS (
            SELECT 1
            FROM `refund_hybrid_backfill_stage` hs2
            JOIN `refund_hybrid_backfill_batch` hb2
                ON hb2.`backfill_batch_id` = hs2.`backfill_batch_id`
            WHERE hs2.`incident_id` = i.`incident_id`
              AND hb2.`batch_status` IN ('COMPLETED', 'COMPLETED_WITH_ERRORS')
      );

    INSERT INTO `refund_hybrid_backfill_batch` (
        `batch_uuid`,
        `requested_refund_count`,
        `requested_batch_size`,
        `dry_run_flag`,
        `batch_status`,
        `current_total_incidents_before`,
        `current_total_refunds_before`,
        `current_total_candidates_before`,
        `started_at`,
        `summary_message`
    ) VALUES (
        v_batch_uuid,
        v_target_refund_count,
        v_effective_batch_size,
        CASE WHEN COALESCE(p_dry_run, 1) <> 0 THEN 1 ELSE 0 END,
        'PLANNING',
        v_total_incidents_before,
        v_total_refunds_before,
        v_total_candidates_before,
        CURRENT_TIMESTAMP,
        'Hybrid refund backfill batch created.'
    );

    SET v_backfill_batch_id = LAST_INSERT_ID();

    SELECT MAX(CASE WHEN `status_name` = 'Delivered To Address' THEN `package_status_id` END),
           MAX(CASE WHEN `status_name` = 'Delivered' THEN `package_status_id` END),
           MAX(CASE WHEN `status_name` = 'Returned' THEN `package_status_id` END),
           MAX(CASE WHEN `status_name` = 'Cancelled' THEN `package_status_id` END),
           MAX(CASE WHEN `status_name` = 'Picked Up By Customer' THEN `package_status_id` END),
           MAX(CASE WHEN `status_name` = 'SmartLocker Pickup Completed' THEN `package_status_id` END)
    INTO v_ps_delivered_to_address,
         v_ps_delivered,
         v_ps_returned,
         v_ps_cancelled,
         v_ps_picked_up,
         v_ps_smartlocker_completed
    FROM `package_status`;

    SELECT MAX(CASE WHEN `status_name` = 'Open' THEN `incident_status_id` END),
           MAX(CASE WHEN `status_name` = 'Investigating' THEN `incident_status_id` END),
           MAX(CASE WHEN `status_name` = 'Resolved' THEN `incident_status_id` END),
           MAX(CASE WHEN `status_name` = 'Closed' THEN `incident_status_id` END)
    INTO v_is_open,
         v_is_investigating,
         v_is_resolved,
         v_is_closed
    FROM `incident_status`;

    SELECT MAX(CASE WHEN `severity_name` = 'High' THEN `incident_severity_id` END),
           MAX(CASE WHEN `severity_name` = 'Critical' THEN `incident_severity_id` END)
    INTO v_sev_high,
         v_sev_critical
    FROM `incident_severity`;

    SELECT MAX(CASE WHEN `type_name` = 'Lost Package' THEN `incident_type_id` END),
           MAX(CASE WHEN `type_name` = 'Damaged Package' THEN `incident_type_id` END),
           MAX(CASE WHEN `type_name` = 'Delayed Delivery' THEN `incident_type_id` END),
           MAX(CASE WHEN `type_name` = 'Customer Complaint' THEN `incident_type_id` END),
           MAX(CASE WHEN `type_name` = 'Tracking Error' THEN `incident_type_id` END),
           MAX(CASE WHEN `type_name` = 'Facility Issue' THEN `incident_type_id` END),
           MAX(CASE WHEN `type_name` = 'Other' THEN `incident_type_id` END),
           MAX(CASE WHEN `type_name` = 'Cancelled Package' THEN `incident_type_id` END),
           MAX(CASE WHEN `type_name` = 'Returned Package' THEN `incident_type_id` END)
    INTO v_it_lost,
         v_it_damaged,
         v_it_delayed,
         v_it_customer_complaint,
         v_it_tracking_error,
         v_it_facility_issue,
         v_it_other,
         v_it_cancelled,
         v_it_returned
    FROM `incident_type`;

    IF v_is_open IS NULL
       OR v_is_investigating IS NULL
       OR v_is_resolved IS NULL
       OR v_is_closed IS NULL
       OR v_sev_high IS NULL
       OR v_sev_critical IS NULL
       OR v_it_lost IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Required incident lookup values are missing. Confirm Open, Investigating, Resolved, Closed, High, Critical, and Lost Package exist.';
    END IF;

    IF v_ps_returned IS NULL
       AND v_ps_cancelled IS NULL
       AND v_ps_delivered_to_address IS NULL
       AND v_ps_delivered IS NULL
       AND v_ps_picked_up IS NULL
       AND v_ps_smartlocker_completed IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'No usable final package statuses were found for the hybrid refund backfill.';
    END IF;

    INSERT INTO `refund_hybrid_backfill_stage` (
        `backfill_batch_id`,
        `stage_sequence`,
        `deterministic_seed`,
        `incident_id`,
        `package_id`,
        `package_movement_id`,
        `customer_id`,
        `old_incident_type_id`,
        `old_incident_status_id`,
        `old_incident_severity_id`,
        `old_package_status_id`,
        `old_incident_type_name`,
        `old_incident_status_name`,
        `old_incident_severity_name`,
        `old_package_status_name`,
        `source_actual_shipping_charge`,
        `selected_refund_status`,
        `stage_status`
    )
    SELECT
        v_backfill_batch_id,
        x.`stage_sequence`,
        x.`deterministic_seed`,
        x.`incident_id`,
        x.`package_id`,
        x.`package_movement_id`,
        x.`customer_id`,
        x.`incident_type_id`,
        x.`incident_status_id`,
        x.`incident_severity_id`,
        x.`package_status_id`,
        x.`incident_type_name`,
        x.`incident_status_name`,
        x.`incident_severity_name`,
        x.`package_status_name`,
        x.`actual_shipping_charge`,
        'Pending',
        'PLANNED'
    FROM (
        SELECT
            ROW_NUMBER() OVER (
                ORDER BY CRC32(CONCAT(i.`incident_id`, ':', v_backfill_batch_id)), i.`incident_id`
            ) AS `stage_sequence`,
            CAST(CRC32(CONCAT(i.`incident_id`, ':', v_backfill_batch_id)) AS UNSIGNED) AS `deterministic_seed`,
            i.`incident_id`,
            i.`package_id`,
            i.`package_movement_id`,
            p.`recipient_customer_id` AS `customer_id`,
            i.`incident_type_id`,
            i.`incident_status_id`,
            i.`incident_severity_id`,
            p.`package_status_id`,
            it.`type_name` AS `incident_type_name`,
            ist.`status_name` AS `incident_status_name`,
            isev.`severity_name` AS `incident_severity_name`,
            ps.`status_name` AS `package_status_name`,
            sc.`actual_shipping_charge`
        FROM `incident` i
        JOIN `package` p
            ON p.`package_id` = i.`package_id`
        JOIN `package_status` ps
            ON ps.`package_status_id` = p.`package_status_id`
        JOIN `incident_type` it
            ON it.`incident_type_id` = i.`incident_type_id`
        JOIN `incident_status` ist
            ON ist.`incident_status_id` = i.`incident_status_id`
        JOIN `incident_severity` isev
            ON isev.`incident_severity_id` = i.`incident_severity_id`
        JOIN `shipping_cost` sc
            ON sc.`package_id` = p.`package_id`
        LEFT JOIN `refunds` r
            ON r.`package_id` = p.`package_id`
        WHERE r.`refund_id` IS NULL
          AND i.`package_id` IS NOT NULL
          AND i.`package_movement_id` IS NOT NULL
          AND sc.`actual_shipping_charge` > 0
          AND NOT EXISTS (
                SELECT 1
                FROM `refund_hybrid_backfill_stage` hs2
                JOIN `refund_hybrid_backfill_batch` hb2
                    ON hb2.`backfill_batch_id` = hs2.`backfill_batch_id`
                WHERE hs2.`incident_id` = i.`incident_id`
                  AND hb2.`batch_status` IN ('COMPLETED', 'COMPLETED_WITH_ERRORS')
          )
        ORDER BY CRC32(CONCAT(i.`incident_id`, ':', v_backfill_batch_id)), i.`incident_id`
        LIMIT v_stage_limit
    ) x;

    UPDATE `refund_hybrid_backfill_stage` s
    SET s.`eligibility_path` = CASE
            WHEN s.`old_incident_type_name` = 'Lost Package' THEN 'SEVERE_OPEN_LOST_EXCEPTION'
            WHEN s.`old_incident_type_name` = 'Returned Package'
                 AND v_ps_returned IS NOT NULL THEN 'FINAL_PACKAGE_STATUS'
            WHEN s.`old_incident_type_name` = 'Cancelled Package'
                 AND v_ps_cancelled IS NOT NULL THEN 'FINAL_PACKAGE_STATUS'
            WHEN s.`old_incident_type_name` = 'Delayed Delivery'
                 AND COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_picked_up, v_ps_smartlocker_completed) IS NOT NULL THEN 'FINAL_PACKAGE_STATUS'
            WHEN s.`old_incident_type_name` = 'Damaged Package'
                 AND COALESCE(v_ps_returned, v_ps_delivered_to_address, v_ps_delivered) IS NOT NULL THEN 'FINAL_PACKAGE_STATUS'
            WHEN s.`old_incident_type_name` = 'Customer Complaint'
                 AND COALESCE(v_ps_delivered_to_address, v_ps_delivered) IS NOT NULL THEN 'FINAL_PACKAGE_STATUS'
            WHEN s.`old_incident_type_name` = 'Facility Issue'
                 AND COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_returned) IS NOT NULL THEN 'FINAL_PACKAGE_STATUS'
            WHEN s.`old_incident_type_name` = 'Tracking Error'
                 AND COALESCE(v_ps_delivered_to_address, v_ps_delivered) IS NOT NULL THEN 'FINAL_PACKAGE_STATUS'
            WHEN s.`old_incident_type_name` = 'Other'
                 AND COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_returned, v_ps_cancelled) IS NOT NULL THEN 'FINAL_PACKAGE_STATUS'
            ELSE 'SKIPPED_NO_SAFE_PATH'
        END,
        s.`new_incident_status_id` = CASE
            WHEN s.`old_incident_type_name` = 'Lost Package'
                THEN CASE WHEN MOD(s.`deterministic_seed`, 2) = 0 THEN v_is_open ELSE v_is_investigating END
            WHEN s.`old_incident_type_name` <> 'Lost Package'
                 AND (
                    (s.`old_incident_type_name` = 'Returned Package' AND v_ps_returned IS NOT NULL)
                    OR (s.`old_incident_type_name` = 'Cancelled Package' AND v_ps_cancelled IS NOT NULL)
                    OR (s.`old_incident_type_name` = 'Delayed Delivery' AND COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_picked_up, v_ps_smartlocker_completed) IS NOT NULL)
                    OR (s.`old_incident_type_name` = 'Damaged Package' AND COALESCE(v_ps_returned, v_ps_delivered_to_address, v_ps_delivered) IS NOT NULL)
                    OR (s.`old_incident_type_name` = 'Customer Complaint' AND COALESCE(v_ps_delivered_to_address, v_ps_delivered) IS NOT NULL)
                    OR (s.`old_incident_type_name` = 'Facility Issue' AND COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_returned) IS NOT NULL)
                    OR (s.`old_incident_type_name` = 'Tracking Error' AND COALESCE(v_ps_delivered_to_address, v_ps_delivered) IS NOT NULL)
                    OR (s.`old_incident_type_name` = 'Other' AND COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_returned, v_ps_cancelled) IS NOT NULL)
                 )
                THEN CASE WHEN MOD(s.`deterministic_seed`, 5) = 0 THEN v_is_closed ELSE v_is_resolved END
            ELSE NULL
        END,
        s.`new_incident_severity_id` = CASE
            WHEN s.`old_incident_type_name` = 'Lost Package'
                THEN CASE WHEN MOD(s.`deterministic_seed`, 2) = 0 THEN v_sev_high ELSE v_sev_critical END
            ELSE s.`old_incident_severity_id`
        END,
        s.`new_package_status_id` = CASE
            WHEN s.`old_incident_type_name` = 'Lost Package' THEN NULL
            WHEN s.`old_incident_type_name` = 'Returned Package' THEN v_ps_returned
            WHEN s.`old_incident_type_name` = 'Cancelled Package' THEN v_ps_cancelled
            WHEN s.`old_incident_type_name` = 'Delayed Delivery' THEN COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_picked_up, v_ps_smartlocker_completed)
            WHEN s.`old_incident_type_name` = 'Damaged Package' THEN COALESCE(v_ps_returned, v_ps_delivered_to_address, v_ps_delivered)
            WHEN s.`old_incident_type_name` = 'Customer Complaint' THEN COALESCE(v_ps_delivered_to_address, v_ps_delivered)
            WHEN s.`old_incident_type_name` = 'Facility Issue' THEN COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_returned)
            WHEN s.`old_incident_type_name` = 'Tracking Error' THEN COALESCE(v_ps_delivered_to_address, v_ps_delivered)
            WHEN s.`old_incident_type_name` = 'Other' THEN
                CASE MOD(s.`deterministic_seed`, 4)
                    WHEN 0 THEN COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_returned, v_ps_cancelled)
                    WHEN 1 THEN COALESCE(v_ps_returned, v_ps_delivered_to_address, v_ps_delivered, v_ps_cancelled)
                    WHEN 2 THEN COALESCE(v_ps_cancelled, v_ps_delivered_to_address, v_ps_delivered, v_ps_returned)
                    ELSE COALESCE(v_ps_delivered, v_ps_delivered_to_address, v_ps_returned, v_ps_cancelled)
                END
            ELSE NULL
        END,
        s.`selected_refund_reason` = CASE
            WHEN s.`old_incident_type_name` = 'Delayed Delivery' THEN 'Late Delivery'
            WHEN s.`old_incident_type_name` = 'Damaged Package' THEN 'Damaged Package'
            WHEN s.`old_incident_type_name` = 'Lost Package' THEN 'Lost Package'
            WHEN s.`old_incident_type_name` = 'Returned Package' THEN 'Returned Package'
            WHEN s.`old_incident_type_name` = 'Cancelled Package' THEN 'Cancelled Package'
            WHEN s.`old_incident_type_name` IN ('Facility Issue', 'Tracking Error') THEN 'Service Failure'
            WHEN s.`old_incident_type_name` = 'Customer Complaint' THEN 'Goodwill Adjustment'
            ELSE 'Other'
        END,
        s.`refund_amount` = CASE
            WHEN COALESCE(s.`source_actual_shipping_charge`, 0) <= 0 THEN NULL
            ELSE GREATEST(
                0.01,
                LEAST(
                    s.`source_actual_shipping_charge`,
                    ROUND(
                        s.`source_actual_shipping_charge` * CASE
                            WHEN s.`old_incident_type_name` = 'Lost Package' THEN 0.75 + (MOD(s.`deterministic_seed`, 26) / 100)
                            WHEN s.`old_incident_type_name` = 'Damaged Package' THEN 0.40 + (MOD(s.`deterministic_seed`, 61) / 100)
                            WHEN s.`old_incident_type_name` = 'Delayed Delivery' THEN 0.10 + (MOD(s.`deterministic_seed`, 41) / 100)
                            WHEN s.`old_incident_type_name` = 'Tracking Error' THEN 0.05 + (MOD(s.`deterministic_seed`, 21) / 100)
                            WHEN s.`old_incident_type_name` = 'Facility Issue' THEN 0.20 + (MOD(s.`deterministic_seed`, 41) / 100)
                            WHEN s.`old_incident_type_name` = 'Customer Complaint' THEN 0.10 + (MOD(s.`deterministic_seed`, 31) / 100)
                            WHEN s.`old_incident_type_name` = 'Returned Package' THEN 0.20 + (MOD(s.`deterministic_seed`, 41) / 100)
                            WHEN s.`old_incident_type_name` = 'Cancelled Package' THEN 0.40 + (MOD(s.`deterministic_seed`, 61) / 100)
                            ELSE 0.10 + (MOD(s.`deterministic_seed`, 21) / 100)
                        END,
                        2
                    )
                )
            )
        END,
        s.`should_create_refund` = CASE
            WHEN COALESCE(s.`source_actual_shipping_charge`, 0) <= 0 THEN 0
            WHEN s.`old_incident_type_name` = 'Lost Package' THEN 1
            WHEN s.`old_incident_type_name` = 'Returned Package'
                 AND v_ps_returned IS NOT NULL THEN 1
            WHEN s.`old_incident_type_name` = 'Cancelled Package'
                 AND v_ps_cancelled IS NOT NULL THEN 1
            WHEN s.`old_incident_type_name` = 'Delayed Delivery'
                 AND COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_picked_up, v_ps_smartlocker_completed) IS NOT NULL THEN 1
            WHEN s.`old_incident_type_name` = 'Damaged Package'
                 AND COALESCE(v_ps_returned, v_ps_delivered_to_address, v_ps_delivered) IS NOT NULL THEN 1
            WHEN s.`old_incident_type_name` = 'Customer Complaint'
                 AND COALESCE(v_ps_delivered_to_address, v_ps_delivered) IS NOT NULL THEN 1
            WHEN s.`old_incident_type_name` = 'Facility Issue'
                 AND COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_returned) IS NOT NULL THEN 1
            WHEN s.`old_incident_type_name` = 'Tracking Error'
                 AND COALESCE(v_ps_delivered_to_address, v_ps_delivered) IS NOT NULL THEN 1
            WHEN s.`old_incident_type_name` = 'Other'
                 AND COALESCE(v_ps_delivered_to_address, v_ps_delivered, v_ps_returned, v_ps_cancelled) IS NOT NULL THEN 1
            ELSE 0
        END
    WHERE s.`backfill_batch_id` = v_backfill_batch_id;

    UPDATE `refund_hybrid_backfill_stage` s
    LEFT JOIN `incident_status` nst
        ON nst.`incident_status_id` = s.`new_incident_status_id`
    LEFT JOIN `incident_severity` nsev
        ON nsev.`incident_severity_id` = s.`new_incident_severity_id`
    LEFT JOIN `package_status` nps
        ON nps.`package_status_id` = s.`new_package_status_id`
    SET s.`new_incident_status_name` = nst.`status_name`,
        s.`new_incident_severity_name` = nsev.`severity_name`,
        s.`new_package_status_name` = nps.`status_name`,
        s.`stage_status` = CASE
            WHEN s.`should_create_refund` = 1 THEN 'PLANNED'
            ELSE 'SKIPPED'
        END,
        s.`failure_reason` = CASE
            WHEN s.`should_create_refund` = 1 THEN NULL
            WHEN COALESCE(s.`source_actual_shipping_charge`, 0) <= 0 THEN 'Missing or non-positive shipping_cost.actual_shipping_charge.'
            WHEN s.`eligibility_path` = 'SKIPPED_NO_SAFE_PATH' THEN 'No safe eligibility path matched the current incident and package status lookups.'
            ELSE 'Row was not marked refundable.'
        END
    WHERE s.`backfill_batch_id` = v_backfill_batch_id;

    SELECT COUNT(*),
           SUM(CASE WHEN `should_create_refund` = 1 THEN 1 ELSE 0 END),
           SUM(CASE WHEN `stage_status` = 'SKIPPED' THEN 1 ELSE 0 END)
    INTO v_planned_stage_count,
         v_planned_refund_count,
         v_skipped_count
    FROM `refund_hybrid_backfill_stage`
    WHERE `backfill_batch_id` = v_backfill_batch_id;

    UPDATE `refund_hybrid_backfill_batch`
    SET `planned_stage_count` = v_planned_stage_count,
        `planned_refund_count` = v_planned_refund_count,
        `skipped_count` = v_skipped_count,
        `batch_status` = CASE
            WHEN COALESCE(p_dry_run, 1) <> 0 THEN 'DRY_RUN_READY'
            ELSE 'APPLYING_CHANGES'
        END,
        `summary_message` = CASE
            WHEN COALESCE(p_dry_run, 1) <> 0 THEN 'Dry run staged metadata only. No incident, package, or refund rows were changed.'
            ELSE 'Hybrid refund backfill staged rows and is applying production updates.'
        END
    WHERE `backfill_batch_id` = v_backfill_batch_id;

    IF COALESCE(p_dry_run, 1) <> 0 THEN
        SELECT v_backfill_batch_id AS `backfill_batch_id`;
        SELECT *
        FROM `refund_hybrid_backfill_batch`
        WHERE `backfill_batch_id` = v_backfill_batch_id;

        SELECT
            `stage_status`,
            COUNT(*) AS `row_count`
        FROM `refund_hybrid_backfill_stage`
        WHERE `backfill_batch_id` = v_backfill_batch_id
        GROUP BY `stage_status`
        ORDER BY `row_count` DESC, `stage_status`;

        SELECT
            `eligibility_path`,
            COUNT(*) AS `row_count`
        FROM `refund_hybrid_backfill_stage`
        WHERE `backfill_batch_id` = v_backfill_batch_id
        GROUP BY `eligibility_path`
        ORDER BY `row_count` DESC, `eligibility_path`;

        LEAVE proc_main;
    END IF;

    UPDATE `incident` i
    JOIN `refund_hybrid_backfill_stage` s
        ON s.`incident_id` = i.`incident_id`
       AND s.`backfill_batch_id` = v_backfill_batch_id
    SET i.`incident_status_id` = COALESCE(s.`new_incident_status_id`, i.`incident_status_id`),
        i.`incident_severity_id` = COALESCE(s.`new_incident_severity_id`, i.`incident_severity_id`),
        i.`resolved_at` = CASE
            WHEN s.`eligibility_path` = 'SEVERE_OPEN_LOST_EXCEPTION' THEN NULL
            WHEN s.`new_incident_status_id` IN (v_is_resolved, v_is_closed) THEN COALESCE(i.`resolved_at`, CURRENT_TIMESTAMP)
            ELSE i.`resolved_at`
        END,
        i.`resolved_by_employee_id` = CASE
            WHEN s.`eligibility_path` = 'SEVERE_OPEN_LOST_EXCEPTION' THEN NULL
            ELSE i.`resolved_by_employee_id`
        END,
        i.`resolution_note` = CASE
            WHEN s.`eligibility_path` = 'SEVERE_OPEN_LOST_EXCEPTION' THEN LEFT(
                CONCAT(
                    COALESCE(NULLIF(i.`resolution_note`, ''), ''),
                    CASE WHEN COALESCE(NULLIF(i.`resolution_note`, ''), '') = '' THEN '' ELSE ' | ' END,
                    'Hybrid refund backfill reopened/kept incident open for severe lost-package refund eligibility.'
                ),
                255
            )
            WHEN s.`eligibility_path` = 'FINAL_PACKAGE_STATUS' THEN LEFT(
                CONCAT(
                    COALESCE(NULLIF(i.`resolution_note`, ''), ''),
                    CASE WHEN COALESCE(NULLIF(i.`resolution_note`, ''), '') = '' THEN '' ELSE ' | ' END,
                    'Hybrid refund backfill aligned the incident with a final package status before requesting a refund.'
                ),
                255
            )
            ELSE i.`resolution_note`
        END,
        i.`updated_at` = CURRENT_TIMESTAMP
    WHERE s.`should_create_refund` = 1;

    UPDATE `refund_hybrid_backfill_stage` s
    SET s.`stage_status` = CASE
            WHEN s.`eligibility_path` = 'FINAL_PACKAGE_STATUS' THEN 'INCIDENT_UPDATED'
            WHEN s.`eligibility_path` = 'SEVERE_OPEN_LOST_EXCEPTION' THEN 'INCIDENT_UPDATED'
            ELSE s.`stage_status`
        END
    WHERE s.`backfill_batch_id` = v_backfill_batch_id
      AND s.`should_create_refund` = 1;

    UPDATE `package` p
    JOIN `refund_hybrid_backfill_stage` s
        ON s.`package_id` = p.`package_id`
       AND s.`backfill_batch_id` = v_backfill_batch_id
    SET p.`package_status_id` = s.`new_package_status_id`,
        p.`updated_at` = CURRENT_TIMESTAMP
    WHERE s.`should_create_refund` = 1
      AND s.`eligibility_path` = 'FINAL_PACKAGE_STATUS'
      AND s.`new_package_status_id` IS NOT NULL
      AND p.`package_status_id` <> s.`new_package_status_id`;

    UPDATE `refund_hybrid_backfill_stage`
    SET `stage_status` = 'PACKAGE_FINALIZED'
    WHERE `backfill_batch_id` = v_backfill_batch_id
      AND `should_create_refund` = 1
      AND `eligibility_path` = 'FINAL_PACKAGE_STATUS';

    OPEN refund_cursor;

    refund_loop: LOOP
        FETCH refund_cursor
        INTO v_stage_id,
             v_incident_id,
             v_customer_id,
             v_refund_amount,
             v_refund_reason;

        IF v_done = 1 THEN
            LEAVE refund_loop;
        END IF;

        SET v_generated_refund_id = NULL;

        BEGIN
            DECLARE v_row_failed TINYINT(1) DEFAULT 0;
            DECLARE v_row_message VARCHAR(1000) DEFAULT NULL;
            DECLARE v_row_sqlstate CHAR(5) DEFAULT '45000';
            DECLARE v_row_errno INT DEFAULT 0;

            DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
            BEGIN
                SET v_row_failed = 1;
                GET DIAGNOSTICS CONDITION 1
                    v_row_sqlstate = RETURNED_SQLSTATE,
                    v_row_errno = MYSQL_ERRNO,
                    v_row_message = MESSAGE_TEXT;
            END;

            CALL `pkg_refund_RequestRefundForIncident`(
                v_incident_id,
                v_customer_id,
                v_refund_amount,
                v_refund_reason,
                CONCAT('Hybrid incident refund backfill batch ', v_backfill_batch_id, '.'),
                v_generated_refund_id
            );

            IF v_row_failed = 1 OR v_generated_refund_id IS NULL THEN
                UPDATE `refund_hybrid_backfill_stage`
                SET `stage_status` = 'FAILED',
                    `failure_reason` = LEFT(
                        CONCAT(
                            'Refund creation failed. SQLSTATE=',
                            COALESCE(v_row_sqlstate, 'UNKNOWN'),
                            ', errno=',
                            COALESCE(v_row_errno, 0),
                            ', message=',
                            COALESCE(v_row_message, 'Unknown SQL error.')
                        ),
                        1000
                    )
                WHERE `stage_id` = v_stage_id;
            ELSE
                UPDATE `refund_hybrid_backfill_stage`
                SET `generated_refund_id` = v_generated_refund_id,
                    `stage_status` = 'COMPLETED',
                    `failure_reason` = NULL
                WHERE `stage_id` = v_stage_id;
            END IF;
        END;
    END LOOP;

    CLOSE refund_cursor;

    SELECT COUNT(*) INTO v_total_incidents_after
    FROM `incident`;

    SELECT COUNT(*) INTO v_total_refunds_after
    FROM `refunds`;

    SELECT
        SUM(CASE WHEN `stage_status` = 'COMPLETED' THEN 1 ELSE 0 END),
        SUM(CASE WHEN `stage_status` = 'FAILED' THEN 1 ELSE 0 END),
        SUM(CASE WHEN `stage_status` = 'SKIPPED' THEN 1 ELSE 0 END)
    INTO v_applied_refund_count,
         v_failed_count,
         v_skipped_count
    FROM `refund_hybrid_backfill_stage`
    WHERE `backfill_batch_id` = v_backfill_batch_id;

    UPDATE `refund_hybrid_backfill_batch`
    SET `applied_refund_count` = COALESCE(v_applied_refund_count, 0),
        `failed_count` = COALESCE(v_failed_count, 0),
        `skipped_count` = COALESCE(v_skipped_count, 0),
        `current_total_incidents_after` = v_total_incidents_after,
        `current_total_refunds_after` = v_total_refunds_after,
        `completed_at` = CURRENT_TIMESTAMP,
        `batch_status` = CASE
            WHEN COALESCE(v_failed_count, 0) > 0 THEN 'COMPLETED_WITH_ERRORS'
            ELSE 'COMPLETED'
        END,
        `summary_message` = LEFT(
            CONCAT(
                'Hybrid refund backfill batch ',
                v_backfill_batch_id,
                ' planned ',
                COALESCE(v_planned_refund_count, 0),
                ' refund candidates, created ',
                COALESCE(v_applied_refund_count, 0),
                ' refunds, skipped ',
                COALESCE(v_skipped_count, 0),
                ', failed ',
                COALESCE(v_failed_count, 0),
                '.'
            ),
            1000
        )
    WHERE `backfill_batch_id` = v_backfill_batch_id;

    SELECT v_backfill_batch_id AS `backfill_batch_id`;

    SELECT *
    FROM `refund_hybrid_backfill_batch`
    WHERE `backfill_batch_id` = v_backfill_batch_id;

    SELECT
        `stage_status`,
        COUNT(*) AS `row_count`
    FROM `refund_hybrid_backfill_stage`
    WHERE `backfill_batch_id` = v_backfill_batch_id
    GROUP BY `stage_status`
    ORDER BY `row_count` DESC, `stage_status`;

    SELECT
        `eligibility_path`,
        COUNT(*) AS `row_count`
    FROM `refund_hybrid_backfill_stage`
    WHERE `backfill_batch_id` = v_backfill_batch_id
    GROUP BY `eligibility_path`
    ORDER BY `row_count` DESC, `eligibility_path`;
END $$

DELIMITER ;
