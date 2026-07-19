USE `postal_bi_system`;

DROP PROCEDURE IF EXISTS `pkg_incident_ReportInterruptedScenarioBatch`;
DELIMITER $$

CREATE PROCEDURE `pkg_incident_ReportInterruptedScenarioBatch`(
    IN p_batch_id BIGINT
)
proc_validate: BEGIN
    DECLARE v_batch_exists INT DEFAULT 0;

    SELECT COUNT(*) INTO v_batch_exists
    FROM `pkg_interrupt_batch`
    WHERE `batch_id` = p_batch_id;

    IF v_batch_exists = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'p_batch_id does not reference an existing pkg_interrupt_batch row.';
    END IF;

    SELECT
        b.`batch_id`,
        b.`batch_uuid`,
        b.`batch_status`,
        b.`dry_run_flag`,
        b.`route_mode`,
        b.`refund_metric_mode`,
        b.`requested_batch_size`,
        b.`planned_package_count`,
        b.`planned_refund_count`,
        b.`estimated_remaining_packages_needed`,
        b.`current_total_packages_before`,
        b.`current_total_packages_after`,
        b.`current_total_incidents_before`,
        b.`current_total_incidents_after`,
        b.`current_total_refund_records_before`,
        b.`current_total_refund_records_after`,
        b.`current_total_paid_refunds_before`,
        b.`current_total_paid_refunds_after`,
        b.`current_refund_record_rate_before`,
        b.`current_paid_refund_rate_before`,
        b.`current_approved_or_paid_refund_rate_before`,
        b.`final_refund_record_rate`,
        b.`final_paid_refund_rate`,
        b.`final_approved_or_paid_refund_rate`,
        CASE
            WHEN b.`final_refund_record_rate` BETWEEN b.`min_refund_rate` AND b.`max_refund_rate` THEN 'YES'
            ELSE 'NO'
        END AS `refund_record_rate_within_range`,
        b.`summary_message`
    FROM `pkg_interrupt_batch` b
    WHERE b.`batch_id` = p_batch_id;

    WITH generated_packages AS (
        SELECT DISTINCT s.`generated_package_id` AS `package_id`
        FROM `pkg_interrupt_stage` s
        WHERE s.`batch_id` = p_batch_id
          AND s.`generated_package_id` IS NOT NULL
    ),
    latest_movement AS (
        SELECT
            pm.`package_id`,
            pm.`package_movement_id`,
            pm.`event_timestamp`,
            ROW_NUMBER() OVER (
                PARTITION BY pm.`package_id`
                ORDER BY pm.`event_timestamp` DESC, pm.`package_movement_id` DESC
            ) AS rn
        FROM `package_movement` pm
        JOIN `generated_packages` gp
            ON gp.`package_id` = pm.`package_id`
    ),
    duplicate_incidents AS (
        SELECT
            i.`package_id`,
            i.`package_movement_id`,
            COUNT(*) AS `duplicate_count`
        FROM `incident` i
        JOIN `pkg_interrupt_stage` s
            ON s.`batch_id` = p_batch_id
           AND s.`generated_package_id` = i.`package_id`
        GROUP BY i.`package_id`, i.`package_movement_id`
    ),
    duplicate_refunds AS (
        SELECT
            r.`incident_id`,
            COUNT(*) AS `duplicate_count`
        FROM `refunds` r
        JOIN `pkg_interrupt_stage` s
            ON s.`batch_id` = p_batch_id
           AND s.`generated_incident_id` = r.`incident_id`
        GROUP BY r.`incident_id`
    ),
    duplicate_lockers AS (
        SELECT
            s.`selected_locker_id`,
            COUNT(*) AS `duplicate_count`
        FROM `pkg_interrupt_stage` s
        WHERE s.`batch_id` = p_batch_id
          AND s.`selected_locker_id` IS NOT NULL
        GROUP BY s.`selected_locker_id`
        HAVING COUNT(*) > 1
    )
    SELECT
        SUM(CASE WHEN s.`generated_package_id` IS NOT NULL AND s.`generated_incident_id` IS NULL THEN 1 ELSE 0 END) AS `generated_packages_without_generated_incidents`,
        SUM(CASE WHEN i.`incident_id` IS NOT NULL AND pm.`package_movement_id` IS NULL THEN 1 ELSE 0 END) AS `generated_incidents_without_package_movement`,
        SUM(CASE WHEN i.`incident_id` IS NOT NULL AND pm.`package_id` IS NOT NULL AND NOT (i.`package_id` <=> pm.`package_id`) THEN 1 ELSE 0 END) AS `generated_incident_package_mismatches`,
        SUM(CASE WHEN i.`incident_id` IS NOT NULL AND lm.`package_movement_id` IS NOT NULL AND i.`package_movement_id` <> lm.`package_movement_id` THEN 1 ELSE 0 END) AS `generated_incidents_not_attached_to_latest_movement`,
        SUM(CASE WHEN i.`incident_id` IS NOT NULL AND EXISTS (
            SELECT 1
            FROM `package_movement` pm_after
            WHERE pm_after.`package_id` = s.`generated_package_id`
              AND pm_after.`event_timestamp` > i.`incident_date`
        ) THEN 1 ELSE 0 END) AS `generated_packages_that_moved_after_incident`,
        SUM(CASE WHEN r.`refund_id` IS NOT NULL AND r.`refund_amount` IS NULL THEN 1 ELSE 0 END) AS `generated_refunds_with_null_refund_amount`,
        SUM(CASE WHEN r.`refund_id` IS NOT NULL AND COALESCE(r.`refund_amount`, 0) <= 0 THEN 1 ELSE 0 END) AS `generated_refunds_with_non_positive_refund_amount`,
        SUM(CASE WHEN r.`refund_id` IS NOT NULL AND s.`eligible_refund_base_amount` IS NOT NULL AND r.`refund_amount` > s.`eligible_refund_base_amount` THEN 1 ELSE 0 END) AS `generated_refunds_exceeding_eligible_base_amount`,
        SUM(CASE WHEN i.`incident_id` IS NOT NULL AND s.`incident_facility_id` IS NOT NULL AND d_emp.`facility_id` IS NOT NULL AND d_emp.`facility_id` <> s.`incident_facility_id` THEN 1 ELSE 0 END) AS `generated_incidents_with_employee_facility_mismatch`,
        SUM(CASE WHEN di.`duplicate_count` > 1 THEN 1 ELSE 0 END) AS `duplicate_incidents_for_same_package_movement`,
        SUM(CASE WHEN dr.`duplicate_count` > 1 THEN 1 ELSE 0 END) AS `duplicate_refunds_for_same_generated_incident`,
        (SELECT COUNT(*) FROM `duplicate_lockers`) AS `duplicate_smartlocker_assignments_within_batch`,
        SUM(CASE WHEN s.`stage_status` = 'FAILED' AND s.`generated_package_id` IS NOT NULL THEN 1 ELSE 0 END) AS `failed_scenarios_with_generated_package_id`
    FROM `pkg_interrupt_stage` s
    LEFT JOIN `incident` i
        ON i.`incident_id` = s.`generated_incident_id`
    LEFT JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    LEFT JOIN `package_movement` pm
        ON pm.`package_movement_id` = i.`package_movement_id`
    LEFT JOIN `latest_movement` lm
        ON lm.`package_id` = s.`generated_package_id`
       AND lm.`rn` = 1
    LEFT JOIN `employee` e_inc
        ON e_inc.`employee_id` = i.`reported_by_employee_id`
    LEFT JOIN `departments` d_emp
        ON d_emp.`department_id` = e_inc.`department_id`
    LEFT JOIN `duplicate_incidents` di
        ON di.`package_id` = i.`package_id`
       AND di.`package_movement_id` = i.`package_movement_id`
    LEFT JOIN `duplicate_refunds` dr
        ON dr.`incident_id` = s.`generated_incident_id`
    WHERE s.`batch_id` = p_batch_id;

    SELECT
        s.`stage_status`,
        COUNT(*) AS `scenario_count`
    FROM `pkg_interrupt_stage` s
    WHERE s.`batch_id` = p_batch_id
    GROUP BY s.`stage_status`
    ORDER BY `scenario_count` DESC, s.`stage_status`;

    SELECT
        it.`type_name` AS `incident_type`,
        COUNT(*) AS `incident_count`
    FROM `pkg_interrupt_stage` s
    JOIN `incident` i
        ON i.`incident_id` = s.`generated_incident_id`
    JOIN `incident_type` it
        ON it.`incident_type_id` = i.`incident_type_id`
    WHERE s.`batch_id` = p_batch_id
    GROUP BY it.`type_name`
    ORDER BY `incident_count` DESC, it.`type_name`;

    SELECT
        sev.`severity_name`,
        COUNT(*) AS `incident_count`
    FROM `pkg_interrupt_stage` s
    JOIN `incident` i
        ON i.`incident_id` = s.`generated_incident_id`
    JOIN `incident_severity` sev
        ON sev.`incident_severity_id` = i.`incident_severity_id`
    WHERE s.`batch_id` = p_batch_id
    GROUP BY sev.`severity_name`
    ORDER BY `incident_count` DESC, sev.`severity_name`;

    SELECT
        ist.`status_name` AS `incident_status`,
        COUNT(*) AS `incident_count`
    FROM `pkg_interrupt_stage` s
    JOIN `incident` i
        ON i.`incident_id` = s.`generated_incident_id`
    JOIN `incident_status` ist
        ON ist.`incident_status_id` = i.`incident_status_id`
    WHERE s.`batch_id` = p_batch_id
    GROUP BY ist.`status_name`
    ORDER BY `incident_count` DESC, ist.`status_name`;

    SELECT
        r.`refund_status`,
        COUNT(*) AS `refund_count`
    FROM `pkg_interrupt_stage` s
    JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    WHERE s.`batch_id` = p_batch_id
    GROUP BY r.`refund_status`
    ORDER BY `refund_count` DESC, r.`refund_status`;

    SELECT
        CASE
            WHEN r.`refund_amount` < 10 THEN '00.00-09.99'
            WHEN r.`refund_amount` < 25 THEN '10.00-24.99'
            WHEN r.`refund_amount` < 50 THEN '25.00-49.99'
            WHEN r.`refund_amount` < 75 THEN '50.00-74.99'
            WHEN r.`refund_amount` < 100 THEN '75.00-99.99'
            ELSE '100.00+'
        END AS `refund_amount_band`,
        COUNT(*) AS `refund_count`,
        ROUND(AVG(r.`refund_amount`), 2) AS `avg_refund_amount`
    FROM `pkg_interrupt_stage` s
    JOIN `refunds` r
        ON r.`refund_id` = s.`generated_refund_id`
    WHERE s.`batch_id` = p_batch_id
    GROUP BY `refund_amount_band`
    ORDER BY MIN(r.`refund_amount`);

    SELECT
        s.`interruption_phase`,
        s.`incident_facility_id`,
        COUNT(*) AS `scenario_count`
    FROM `pkg_interrupt_stage` s
    WHERE s.`batch_id` = p_batch_id
    GROUP BY s.`interruption_phase`, s.`incident_facility_id`
    ORDER BY `scenario_count` DESC, s.`interruption_phase`, s.`incident_facility_id`;

    SELECT
        s.`service_type_name`,
        COUNT(*) AS `scenario_count`
    FROM `pkg_interrupt_stage` s
    WHERE s.`batch_id` = p_batch_id
    GROUP BY s.`service_type_name`
    ORDER BY `scenario_count` DESC, s.`service_type_name`;

    SELECT
        s.`package_flow_type_name`,
        COUNT(*) AS `scenario_count`
    FROM `pkg_interrupt_stage` s
    WHERE s.`batch_id` = p_batch_id
    GROUP BY s.`package_flow_type_name`
    ORDER BY `scenario_count` DESC, s.`package_flow_type_name`;

    SELECT
        s.`scenario_id`,
        HEX(s.`generated_package_id`) AS `generated_package_id`,
        s.`service_type_name`,
        s.`package_flow_type_name`,
        s.`interruption_phase`,
        s.`selected_incident_type_name`,
        s.`selected_severity_name`,
        s.`selected_incident_status_name`,
        s.`selected_refund_status`,
        s.`incident_facility_id`,
        s.`latest_facility_id`,
        s.`incident_employee_id`,
        s.`eligible_refund_base_amount`,
        s.`refund_amount`,
        s.`stage_status`,
        s.`review_status`,
        s.`failure_reason`
    FROM `pkg_interrupt_stage` s
    WHERE s.`batch_id` = p_batch_id
      AND s.`stage_status` IN ('FAILED')
    ORDER BY s.`scenario_id`
    LIMIT 250;
END $$

DELIMITER ;
