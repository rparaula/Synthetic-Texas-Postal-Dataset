USE `postal_bi_system`;

/*
  Fixed interrupted-package generator.

  Notes:
    - main wrapper keeps the original six-parameter signature
    - extended procedure adds route mode, refund metric mode, and override flag
    - dry run writes staging rows only
    - apply loop uses a scoped cursor-fetch handler only for FETCH
*/

DROP PROCEDURE IF EXISTS `pkg_incident_GenerateInterruptedPackageScenarios`;
DROP PROCEDURE IF EXISTS `pkg_incident_GenerateInterruptedPackageScenariosEx`;

DELIMITER $$

CREATE PROCEDURE `pkg_incident_GenerateInterruptedPackageScenariosEx`(
    IN p_target_refund_rate DECIMAL(10,6),
    IN p_min_refund_rate DECIMAL(10,6),
    IN p_max_refund_rate DECIMAL(10,6),
    IN p_incident_to_refund_rate DECIMAL(10,6),
    IN p_batch_size INT,
    IN p_dry_run TINYINT,
    IN p_route_mode VARCHAR(20),
    IN p_refund_metric_mode VARCHAR(30),
    IN p_allow_generation_override TINYINT
)
proc_main: BEGIN
    DECLARE v_batch_id BIGINT DEFAULT NULL;
    DECLARE v_batch_uuid CHAR(36) DEFAULT UUID();
    DECLARE v_route_mode VARCHAR(20) DEFAULT 'SIMPLE';
    DECLARE v_refund_metric_mode VARCHAR(30) DEFAULT 'refund_record_rate';
    DECLARE v_allow_generation_override TINYINT DEFAULT 0;
    DECLARE v_batch_size INT DEFAULT 0;

    DECLARE v_total_packages_before BIGINT DEFAULT 0;
    DECLARE v_total_incidents_before BIGINT DEFAULT 0;
    DECLARE v_total_refunds_before BIGINT DEFAULT 0;
    DECLARE v_total_paid_refunds_before BIGINT DEFAULT 0;
    DECLARE v_total_approved_or_paid_refunds_before BIGINT DEFAULT 0;
    DECLARE v_refund_record_rate_before DECIMAL(10,6) DEFAULT 0;
    DECLARE v_paid_refund_rate_before DECIMAL(10,6) DEFAULT 0;
    DECLARE v_approved_or_paid_refund_rate_before DECIMAL(10,6) DEFAULT 0;
    DECLARE v_metric_rate_before DECIMAL(10,6) DEFAULT 0;
    DECLARE v_new_packages_needed DECIMAL(18,6) DEFAULT 0;
    DECLARE v_generation_target INT DEFAULT 0;
    DECLARE v_estimated_remaining_packages_needed INT DEFAULT 0;
    DECLARE v_source_pool_count INT DEFAULT 0;
    DECLARE v_invalid_stage_count INT DEFAULT 0;
    DECLARE v_failed_stage_count INT DEFAULT 0;
    DECLARE v_applied_package_count INT DEFAULT 0;
    DECLARE v_applied_incident_count INT DEFAULT 0;
    DECLARE v_applied_refund_count INT DEFAULT 0;
    DECLARE v_planned_refund_count INT DEFAULT 0;
    DECLARE v_error_message TEXT DEFAULT NULL;
    DECLARE v_summary_message VARCHAR(1000) DEFAULT NULL;

    DECLARE v_scenario_id BIGINT DEFAULT NULL;
    DECLARE v_cursor_done TINYINT DEFAULT 0;

    DECLARE v_row_failed TINYINT DEFAULT 0;
    DECLARE v_row_error TEXT DEFAULT NULL;

    DECLARE v_package_flow_type_name VARCHAR(30);
    DECLARE v_package_flow_type_id INT;
    DECLARE v_service_type_name VARCHAR(30);
    DECLARE v_recipient_customer_id BINARY(16);
    DECLARE v_sender_customer_id BINARY(16);
    DECLARE v_sender_business_id BINARY(16);
    DECLARE v_origin_facility_id INT;
    DECLARE v_destination_facility_id INT;
    DECLARE v_incident_facility_id INT;
    DECLARE v_selected_locker_id INT;
    DECLARE v_interruption_phase VARCHAR(40);
    DECLARE v_source_contents VARCHAR(30);
    DECLARE v_source_weight_oz DECIMAL(8,2);
    DECLARE v_source_length_in DECIMAL(8,2);
    DECLARE v_source_width_in DECIMAL(8,2);
    DECLARE v_source_height_in DECIMAL(8,2);
    DECLARE v_received_date DATETIME;
    DECLARE v_expected_delivery_date DATETIME;
    DECLARE v_origin_sort_timestamp DATETIME;
    DECLARE v_sent_origin_timestamp DATETIME;
    DECLARE v_arrival_timestamp DATETIME;
    DECLARE v_destination_sort_timestamp DATETIME;
    DECLARE v_ready_timestamp DATETIME;
    DECLARE v_incident_timestamp DATETIME;
    DECLARE v_origin_employee_id INT;
    DECLARE v_origin_sort_employee_id INT;
    DECLARE v_sent_origin_employee_id INT;
    DECLARE v_arrival_employee_id INT;
    DECLARE v_destination_sort_employee_id INT;
    DECLARE v_ready_employee_id INT;
    DECLARE v_incident_employee_id INT;
    DECLARE v_refund_reviewer_employee_id INT;
    DECLARE v_selected_incident_type_id INT;
    DECLARE v_selected_incident_type_name VARCHAR(50);
    DECLARE v_selected_severity_id INT;
    DECLARE v_selected_severity_name VARCHAR(30);
    DECLARE v_selected_incident_status_name VARCHAR(30);
    DECLARE v_should_refund TINYINT;
    DECLARE v_selected_refund_status VARCHAR(15);
    DECLARE v_selected_refund_reason VARCHAR(50);
    DECLARE v_mapped_package_status_id INT;
    DECLARE v_generated_package_id BINARY(16) DEFAULT NULL;
    DECLARE v_generated_package_movement_id INT DEFAULT NULL;
    DECLARE v_generated_incident_id INT DEFAULT NULL;
    DECLARE v_generated_refund_id INT DEFAULT NULL;
    DECLARE v_generated_locker_assignment_id INT DEFAULT NULL;
    DECLARE v_latest_facility_id INT DEFAULT NULL;
    DECLARE v_current_facility_id INT DEFAULT NULL;
    DECLARE v_latest_movement_id INT DEFAULT NULL;
    DECLARE v_latest_event_type_name VARCHAR(80) DEFAULT NULL;
    DECLARE v_latest_status_name VARCHAR(30) DEFAULT NULL;
    DECLARE v_latest_event_timestamp DATETIME DEFAULT NULL;
    DECLARE v_is_in_transit TINYINT DEFAULT 0;
    DECLARE v_open_from_facility_id INT DEFAULT NULL;
    DECLARE v_open_to_facility_id INT DEFAULT NULL;
    DECLARE v_source_actual_shipping_charge DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_eligible_refund_base_amount DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_actual_shipping_charge DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_generated_actual_shipping_charge DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_refund_amount DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_refund_factor DECIMAL(10,4) DEFAULT NULL;
    DECLARE v_apply_note VARCHAR(500) DEFAULT NULL;
    DECLARE v_resolution_note VARCHAR(255) DEFAULT NULL;
    DECLARE v_cancelled_movement_id INT DEFAULT NULL;

    DECLARE cur_apply CURSOR FOR
        SELECT s.`scenario_id`
        FROM `pkg_interrupt_stage` s
        WHERE s.`batch_id` = v_batch_id
          AND s.`stage_status` = 'PLANNED'
        ORDER BY s.`scenario_id`;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;

        IF v_batch_id IS NOT NULL THEN
            UPDATE `pkg_interrupt_batch`
            SET
                `batch_status` = 'FAILED',
                `summary_message` = LEFT(COALESCE(v_error_message, 'Generator failed due to SQL exception.'), 1000)
            WHERE `batch_id` = v_batch_id;
        END IF;

        RESIGNAL;
    END;

    SET v_route_mode = UPPER(COALESCE(p_route_mode, 'SIMPLE'));
    SET v_refund_metric_mode = LOWER(COALESCE(p_refund_metric_mode, 'refund_record_rate'));
    SET v_allow_generation_override = CASE WHEN COALESCE(p_allow_generation_override, 0) <> 0 THEN 1 ELSE 0 END;
    SET v_batch_size = COALESCE(p_batch_size, 0);

    IF p_target_refund_rate IS NULL OR p_target_refund_rate <= 0 OR p_target_refund_rate >= 1 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'p_target_refund_rate must be between 0 and 1.';
    END IF;
    IF p_min_refund_rate IS NULL OR p_min_refund_rate <= 0 OR p_min_refund_rate >= p_target_refund_rate THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'p_min_refund_rate must be greater than 0 and less than p_target_refund_rate.';
    END IF;
    IF p_max_refund_rate IS NULL OR p_max_refund_rate <= p_target_refund_rate OR p_max_refund_rate >= 1 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'p_max_refund_rate must be greater than p_target_refund_rate and less than 1.';
    END IF;
    IF p_incident_to_refund_rate IS NULL OR p_incident_to_refund_rate <= p_target_refund_rate OR p_incident_to_refund_rate >= 1 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'p_incident_to_refund_rate must be greater than p_target_refund_rate and less than 1.';
    END IF;
    IF v_batch_size <= 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'p_batch_size must be positive.';
    END IF;
    IF v_batch_size > 2000 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'p_batch_size must not exceed 2000. Start with 100 to 250.';
    END IF;
    IF p_dry_run NOT IN (0, 1) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'p_dry_run must be 0 or 1.';
    END IF;
    IF v_route_mode NOT IN ('SIMPLE', 'REALISTIC') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'p_route_mode must be SIMPLE or REALISTIC.';
    END IF;
    IF v_refund_metric_mode NOT IN ('refund_record_rate', 'paid_refund_rate', 'approved_or_paid_refund_rate') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'p_refund_metric_mode must be refund_record_rate, paid_refund_rate, or approved_or_paid_refund_rate.';
    END IF;

    SELECT COUNT(*) INTO v_total_packages_before FROM `package`;
    SELECT COUNT(*) INTO v_total_incidents_before FROM `incident`;
    SELECT COUNT(*) INTO v_total_refunds_before FROM `refunds`;
    SELECT COUNT(*) INTO v_total_paid_refunds_before FROM `refunds` WHERE `refund_status` = 'Paid';
    SELECT COUNT(*) INTO v_total_approved_or_paid_refunds_before FROM `refunds` WHERE `refund_status` IN ('Approved', 'Paid');

    IF v_total_packages_before = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'package is empty; generation requires an existing populated OLTP schema.';
    END IF;

    SET v_refund_record_rate_before = v_total_refunds_before / v_total_packages_before;
    SET v_paid_refund_rate_before = v_total_paid_refunds_before / v_total_packages_before;
    SET v_approved_or_paid_refund_rate_before = v_total_approved_or_paid_refunds_before / v_total_packages_before;
    SET v_metric_rate_before = CASE v_refund_metric_mode
        WHEN 'paid_refund_rate' THEN v_paid_refund_rate_before
        WHEN 'approved_or_paid_refund_rate' THEN v_approved_or_paid_refund_rate_before
        ELSE v_refund_record_rate_before
    END;

    IF v_metric_rate_before > p_max_refund_rate THEN
        SELECT
            v_total_packages_before AS `current_total_packages`,
            v_total_incidents_before AS `current_total_incidents`,
            v_total_refunds_before AS `current_total_refund_records`,
            v_total_paid_refunds_before AS `current_total_paid_refunds`,
            v_total_approved_or_paid_refunds_before AS `current_total_approved_or_paid_refunds`,
            v_refund_record_rate_before AS `current_refund_record_rate`,
            v_paid_refund_rate_before AS `current_paid_refund_rate`,
            v_approved_or_paid_refund_rate_before AS `current_approved_or_paid_refund_rate`,
            CONCAT('Current ', v_refund_metric_mode, ' is already above the allowed maximum. No generation was performed.') AS `summary_message`;
        LEAVE proc_main;
    END IF;

    IF v_metric_rate_before BETWEEN p_min_refund_rate AND p_max_refund_rate AND v_allow_generation_override = 0 THEN
        SELECT
            v_total_packages_before AS `current_total_packages`,
            v_total_incidents_before AS `current_total_incidents`,
            v_total_refunds_before AS `current_total_refund_records`,
            v_total_paid_refunds_before AS `current_total_paid_refunds`,
            v_total_approved_or_paid_refunds_before AS `current_total_approved_or_paid_refunds`,
            v_refund_record_rate_before AS `current_refund_record_rate`,
            v_paid_refund_rate_before AS `current_paid_refund_rate`,
            v_approved_or_paid_refund_rate_before AS `current_approved_or_paid_refund_rate`,
            CONCAT('Current ', v_refund_metric_mode, ' is already within range. Set override in the extended procedure to force more generation.') AS `summary_message`;
        LEAVE proc_main;
    END IF;

    SET v_new_packages_needed =
        ((p_target_refund_rate * v_total_packages_before) -
            CASE v_refund_metric_mode
                WHEN 'paid_refund_rate' THEN v_total_paid_refunds_before
                WHEN 'approved_or_paid_refund_rate' THEN v_total_approved_or_paid_refunds_before
                ELSE v_total_refunds_before
            END
        ) / (p_incident_to_refund_rate - p_target_refund_rate);

    SET v_generation_target = LEAST(v_batch_size, GREATEST(1, CEIL(GREATEST(v_new_packages_needed, 0))));
    SET v_estimated_remaining_packages_needed = GREATEST(0, CEIL(GREATEST(v_new_packages_needed, 0)) - v_generation_target);

    INSERT INTO `pkg_interrupt_batch` (
        `batch_uuid`,
        `batch_status`,
        `dry_run_flag`,
        `route_mode`,
        `refund_metric_mode`,
        `allow_generation_override`,
        `target_refund_rate`,
        `min_refund_rate`,
        `max_refund_rate`,
        `incident_to_refund_rate`,
        `requested_batch_size`,
        `planned_package_count`,
        `estimated_remaining_packages_needed`,
        `current_total_packages_before`,
        `current_total_incidents_before`,
        `current_total_refund_records_before`,
        `current_total_paid_refunds_before`,
        `current_total_approved_or_paid_refunds_before`,
        `current_refund_record_rate_before`,
        `current_paid_refund_rate_before`,
        `current_approved_or_paid_refund_rate_before`
    )
    VALUES (
        v_batch_uuid,
        CASE WHEN p_dry_run = 1 THEN 'DRY_RUN_STAGING' ELSE 'STAGING' END,
        p_dry_run,
        v_route_mode,
        v_refund_metric_mode,
        v_allow_generation_override,
        p_target_refund_rate,
        p_min_refund_rate,
        p_max_refund_rate,
        p_incident_to_refund_rate,
        v_batch_size,
        v_generation_target,
        v_estimated_remaining_packages_needed,
        v_total_packages_before,
        v_total_incidents_before,
        v_total_refunds_before,
        v_total_paid_refunds_before,
        v_total_approved_or_paid_refunds_before,
        v_refund_record_rate_before,
        v_paid_refund_rate_before,
        v_approved_or_paid_refund_rate_before
    );

    SET v_batch_id = LAST_INSERT_ID();

    /*
      Stage candidate packages from the real schema.
      Employee selection is deterministic and distributed with row_number modulo employee_count.
    */
    INSERT INTO `pkg_interrupt_stage` (
        `batch_id`,
        `scenario_sequence`,
        `scenario_seed`,
        `source_package_id`,
        `package_flow_type_id`,
        `package_flow_type_name`,
        `service_type_id`,
        `service_type_name`,
        `recipient_customer_id`,
        `sender_customer_id`,
        `sender_business_id`,
        `origin_facility_id`,
        `destination_facility_id`,
        `incident_facility_id`,
        `interruption_phase`,
        `selected_incident_type_id`,
        `selected_incident_type_name`,
        `selected_severity_id`,
        `selected_severity_name`,
        `selected_incident_status_id`,
        `selected_incident_status_name`,
        `source_actual_shipping_charge`,
        `eligible_refund_base_amount`,
        `source_contents`,
        `source_weight_oz`,
        `source_length_in`,
        `source_width_in`,
        `source_height_in`,
        `received_date`,
        `expected_delivery_date`,
        `origin_sort_timestamp`,
        `sent_origin_timestamp`,
        `arrival_timestamp`,
        `destination_sort_timestamp`,
        `ready_timestamp`,
        `incident_timestamp`,
        `origin_employee_id`,
        `origin_sort_employee_id`,
        `sent_origin_employee_id`,
        `arrival_employee_id`,
        `destination_sort_employee_id`,
        `ready_employee_id`,
        `incident_employee_id`,
        `refund_reviewer_employee_id`,
        `refund_priority_score`,
        `selected_refund_status`,
        `selected_refund_reason`,
        `dry_run_flag`
    )
    WITH
    source_pool AS (
        SELECT
            p.`package_id` AS `source_package_id`,
            p.`package_flow_type_id`,
            pft.`package_flow_type_name`,
            p.`service_type_id`,
            st.`service_type_name`,
            p.`recipient_customer_id`,
            p.`sender_customer_id`,
            p.`sender_business_id`,
            prp.`planned_origin_facility_id` AS `origin_facility_id`,
            prp.`planned_destination_facility_id` AS `destination_facility_id`,
            LEFT(COALESCE(NULLIF(TRIM(p.`contents`), ''), 'Demo Parcel'), 30) AS `source_contents`,
            GREATEST(COALESCE(p.`weight_oz`, 16.00), 1.00) AS `source_weight_oz`,
            GREATEST(COALESCE(p.`length_in`, 10.00), 4.00) AS `source_length_in`,
            GREATEST(COALESCE(p.`width_in`, 8.00), 4.00) AS `source_width_in`,
            GREATEST(COALESCE(p.`height_in`, 4.00), 1.00) AS `source_height_in`,
            MAX(sc.`actual_shipping_charge`) AS `source_actual_shipping_charge`,
            ROW_NUMBER() OVER (ORDER BY p.`received_date` DESC, HEX(p.`package_id`)) AS `pool_rn`
        FROM `package` p
        JOIN `package_flow_type` pft
            ON pft.`package_flow_type_id` = p.`package_flow_type_id`
        JOIN `service_type` st
            ON st.`service_type_id` = p.`service_type_id`
        JOIN `package_route_plan` prp
            ON prp.`package_id` = p.`package_id`
        LEFT JOIN `shipping_cost` sc
            ON sc.`package_id` = p.`package_id`
        WHERE p.`recipient_customer_id` IS NOT NULL
          AND prp.`planned_origin_facility_id` IS NOT NULL
          AND prp.`planned_destination_facility_id` IS NOT NULL
          AND st.`service_type_name` IN ('Delivery', 'Pickup', 'SmartLocker')
          AND (
              (pft.`package_flow_type_name` = 'P2P' AND p.`sender_customer_id` IS NOT NULL)
              OR
              (pft.`package_flow_type_name` = 'B2C' AND p.`sender_business_id` IS NOT NULL)
          )
        GROUP BY
            p.`package_id`, p.`package_flow_type_id`, pft.`package_flow_type_name`, p.`service_type_id`, st.`service_type_name`,
            p.`recipient_customer_id`, p.`sender_customer_id`, p.`sender_business_id`,
            prp.`planned_origin_facility_id`, prp.`planned_destination_facility_id`,
            p.`contents`, p.`weight_oz`, p.`length_in`, p.`width_in`, p.`height_in`, p.`received_date`
    ),
    counts AS (
        SELECT COUNT(*) AS `source_pool_count`
        FROM `source_pool`
    ),
    seq AS (
        SELECT ROW_NUMBER() OVER (ORDER BY p.`package_id`) AS `scenario_sequence`
        FROM `package` p
        LIMIT v_generation_target
    ),
    seeded AS (
        SELECT
            seq.`scenario_sequence`,
            sp.*,
            CAST(CRC32(CONCAT(v_batch_uuid, ':', seq.`scenario_sequence`, ':', HEX(sp.`source_package_id`))) AS UNSIGNED) AS `scenario_seed`
        FROM `seq`
        CROSS JOIN `counts` c
        JOIN `source_pool` sp
            ON sp.`pool_rn` = MOD((seq.`scenario_sequence` * 97) + (v_batch_id * 13), c.`source_pool_count`) + 1
    ),
    admin_reviewers AS (
        SELECT
            e.`employee_id`,
            ROW_NUMBER() OVER (ORDER BY e.`employee_id`) AS `reviewer_rank`,
            COUNT(*) OVER () AS `reviewer_count`
        FROM `employee` e
        JOIN `departments` d
            ON d.`department_id` = e.`department_id`
        JOIN `facility` f
            ON f.`facility_id` = d.`facility_id`
        JOIN `facility_type` ft
            ON ft.`facility_type_id` = f.`facility_type_id`
        WHERE ft.`facility_type_name` = 'Administrative Office'
    ),
    employee_pool AS (
        SELECT
            d.`facility_id`,
            d.`department_type_id`,
            e.`employee_id`,
            ROW_NUMBER() OVER (
                PARTITION BY d.`facility_id`, d.`department_type_id`
                ORDER BY e.`employee_id`
            ) AS `employee_rank`,
            COUNT(*) OVER (
                PARTITION BY d.`facility_id`, d.`department_type_id`
            ) AS `employee_count`
        FROM `departments` d
        JOIN `employee` e
            ON e.`department_id` = d.`department_id`
    ),
    origin_types AS (
        SELECT f.`facility_id`, f.`facility_type_id`
        FROM `facility` f
    ),
    destination_types AS (
        SELECT f.`facility_id`, f.`facility_type_id`
        FROM `facility` f
    )
    SELECT
        v_batch_id,
        seeded.`scenario_sequence`,
        seeded.`scenario_seed`,
        seeded.`source_package_id`,
        seeded.`package_flow_type_id`,
        seeded.`package_flow_type_name`,
        seeded.`service_type_id`,
        seeded.`service_type_name`,
        seeded.`recipient_customer_id`,
        seeded.`sender_customer_id`,
        seeded.`sender_business_id`,
        seeded.`origin_facility_id`,
        seeded.`destination_facility_id`,
        CASE
            WHEN MOD(seeded.`scenario_seed`, 100) < 60 THEN seeded.`origin_facility_id`
            ELSE seeded.`destination_facility_id`
        END,
        CASE
            WHEN MOD(seeded.`scenario_seed`, 100) < 18 THEN 'ORIGIN_RECEIVED'
            WHEN MOD(seeded.`scenario_seed`, 100) < 38 THEN 'ORIGIN_SORTED'
            WHEN MOD(seeded.`scenario_seed`, 100) < 60 THEN 'SENT_FROM_ORIGIN'
            WHEN MOD(seeded.`scenario_seed`, 100) < 78 THEN 'ARRIVED_AT_DESTINATION'
            WHEN MOD(seeded.`scenario_seed`, 100) < 90 THEN 'DESTINATION_SORTED'
            ELSE 'READY_FOR_SERVICE'
        END,
        it.`incident_type_id`,
        it.`type_name`,
        sev.`incident_severity_id`,
        sev.`severity_name`,
        ist.`incident_status_id`,
        ist.`status_name`,
        seeded.`source_actual_shipping_charge`,
        COALESCE(seeded.`source_actual_shipping_charge`, 10.00),
        seeded.`source_contents`,
        seeded.`source_weight_oz`,
        seeded.`source_length_in`,
        seeded.`source_width_in`,
        seeded.`source_height_in`,
        DATE_ADD(CURRENT_TIMESTAMP, INTERVAL - (MOD(seeded.`scenario_sequence`, 15) + 3) DAY),
        DATE_ADD(DATE_ADD(CURRENT_TIMESTAMP, INTERVAL - (MOD(seeded.`scenario_sequence`, 15) + 3) DAY), INTERVAL 2 DAY),
        DATE_ADD(DATE_ADD(CURRENT_TIMESTAMP, INTERVAL - (MOD(seeded.`scenario_sequence`, 15) + 3) DAY), INTERVAL 2 HOUR),
        DATE_ADD(DATE_ADD(CURRENT_TIMESTAMP, INTERVAL - (MOD(seeded.`scenario_sequence`, 15) + 3) DAY), INTERVAL 5 HOUR),
        DATE_ADD(DATE_ADD(CURRENT_TIMESTAMP, INTERVAL - (MOD(seeded.`scenario_sequence`, 15) + 3) DAY), INTERVAL 14 HOUR),
        DATE_ADD(DATE_ADD(CURRENT_TIMESTAMP, INTERVAL - (MOD(seeded.`scenario_sequence`, 15) + 3) DAY), INTERVAL 16 HOUR),
        DATE_ADD(DATE_ADD(CURRENT_TIMESTAMP, INTERVAL - (MOD(seeded.`scenario_sequence`, 15) + 3) DAY), INTERVAL 18 HOUR),
        DATE_ADD(DATE_ADD(CURRENT_TIMESTAMP, INTERVAL - (MOD(seeded.`scenario_sequence`, 15) + 3) DAY), INTERVAL 19 HOUR),
        ep_recv.`employee_id`,
        ep_origin_sort.`employee_id`,
        ep_send.`employee_id`,
        ep_arrive.`employee_id`,
        ep_dest_sort.`employee_id`,
        ep_ready.`employee_id`,
        ep_incident.`employee_id`,
        ar.`employee_id`,
        (
            CASE it.`type_name`
                WHEN 'Lost Package' THEN 0.90
                WHEN 'Damaged Package' THEN 0.72
                WHEN 'Cancelled Package' THEN 0.68
                WHEN 'Returned Package' THEN 0.55
                WHEN 'Facility Issue' THEN 0.48
                WHEN 'Delayed Delivery' THEN 0.40
                WHEN 'Customer Complaint' THEN 0.34
                WHEN 'Employee Accident' THEN 0.30
                WHEN 'Tracking Error' THEN 0.24
                ELSE 0.18
            END
            + CASE sev.`severity_name`
                WHEN 'Low' THEN 0.00
                WHEN 'Medium' THEN 0.15
                WHEN 'High' THEN 0.35
                ELSE 0.55
            END
            + CASE
                WHEN MOD(seeded.`scenario_seed`, 100) < 18 THEN 0.05
                WHEN MOD(seeded.`scenario_seed`, 100) < 38 THEN 0.10
                WHEN MOD(seeded.`scenario_seed`, 100) < 60 THEN 0.18
                WHEN MOD(seeded.`scenario_seed`, 100) < 78 THEN 0.22
                WHEN MOD(seeded.`scenario_seed`, 100) < 90 THEN 0.26
                ELSE 0.20
            END
            + (MOD(seeded.`scenario_seed`, 1000) / 100000.0)
            + CASE
                WHEN COALESCE(seeded.`source_actual_shipping_charge`, 0) >= 75 THEN 0.12
                WHEN COALESCE(seeded.`source_actual_shipping_charge`, 0) >= 30 THEN 0.06
                ELSE 0.00
            END
        ),
        CASE
            WHEN MOD(seeded.`scenario_seed`, 100) < 35 THEN 'Pending'
            WHEN MOD(seeded.`scenario_seed`, 100) < 65 THEN 'Approved'
            WHEN MOD(seeded.`scenario_seed`, 100) < 82 THEN 'Rejected'
            WHEN MOD(seeded.`scenario_seed`, 100) < 94 THEN 'Paid'
            ELSE 'Cancelled'
        END,
        CASE it.`type_name`
            WHEN 'Delayed Delivery' THEN 'Late Delivery'
            WHEN 'Damaged Package' THEN 'Damaged Package'
            WHEN 'Lost Package' THEN 'Lost Package'
            WHEN 'Returned Package' THEN 'Returned Package'
            WHEN 'Cancelled Package' THEN 'Cancelled Package'
            WHEN 'Facility Issue' THEN 'Service Failure'
            WHEN 'Tracking Error' THEN 'Service Failure'
            WHEN 'Customer Complaint' THEN 'Goodwill Adjustment'
            ELSE 'Other'
        END,
        p_dry_run
    FROM `seeded`
    JOIN `origin_types` ot
        ON ot.`facility_id` = seeded.`origin_facility_id`
    JOIN `destination_types` dt
        ON dt.`facility_id` = seeded.`destination_facility_id`
    LEFT JOIN `package_movement_event_type` met_recv
        ON met_recv.`event_type_name` = 'Received At Facility'
    LEFT JOIN `package_movement_event_type` met_sort
        ON met_sort.`event_type_name` = 'Sorted At Facility'
    LEFT JOIN `package_movement_event_type` met_send
        ON met_send.`event_type_name` = 'Sent To Facility'
    LEFT JOIN `package_movement_event_type` met_arrive
        ON met_arrive.`event_type_name` = 'Arrived At Facility'
    LEFT JOIN `package_movement_event_type` met_ready
        ON met_ready.`event_type_name` = CASE seeded.`service_type_name`
            WHEN 'Delivery' THEN 'Out For Delivery'
            WHEN 'Pickup' THEN 'Ready For Pickup'
            ELSE 'Placed In SmartLocker'
        END
    LEFT JOIN `package_movement_staffing_rule` sr_recv
        ON sr_recv.`package_flow_type_id` = seeded.`package_flow_type_id`
       AND sr_recv.`package_movement_event_type_id` = met_recv.`package_movement_event_type_id`
       AND sr_recv.`facility_type_id` = ot.`facility_type_id`
    LEFT JOIN `package_movement_staffing_rule` sr_origin_sort
        ON sr_origin_sort.`package_flow_type_id` = seeded.`package_flow_type_id`
       AND sr_origin_sort.`package_movement_event_type_id` = met_sort.`package_movement_event_type_id`
       AND sr_origin_sort.`facility_type_id` = ot.`facility_type_id`
    LEFT JOIN `package_movement_staffing_rule` sr_send
        ON sr_send.`package_flow_type_id` = seeded.`package_flow_type_id`
       AND sr_send.`package_movement_event_type_id` = met_send.`package_movement_event_type_id`
       AND sr_send.`facility_type_id` = ot.`facility_type_id`
    LEFT JOIN `package_movement_staffing_rule` sr_arrive
        ON sr_arrive.`package_flow_type_id` = seeded.`package_flow_type_id`
       AND sr_arrive.`package_movement_event_type_id` = met_arrive.`package_movement_event_type_id`
       AND sr_arrive.`facility_type_id` = dt.`facility_type_id`
    LEFT JOIN `package_movement_staffing_rule` sr_dest_sort
        ON sr_dest_sort.`package_flow_type_id` = seeded.`package_flow_type_id`
       AND sr_dest_sort.`package_movement_event_type_id` = met_sort.`package_movement_event_type_id`
       AND sr_dest_sort.`facility_type_id` = dt.`facility_type_id`
    LEFT JOIN `package_movement_staffing_rule` sr_ready
        ON sr_ready.`package_flow_type_id` = seeded.`package_flow_type_id`
       AND sr_ready.`package_movement_event_type_id` = met_ready.`package_movement_event_type_id`
       AND sr_ready.`facility_type_id` = dt.`facility_type_id`
    LEFT JOIN `employee_pool` ep_recv
        ON ep_recv.`facility_id` = seeded.`origin_facility_id`
       AND ep_recv.`department_type_id` = sr_recv.`required_department_type_id`
       AND ep_recv.`employee_rank` = MOD(seeded.`scenario_seed`, ep_recv.`employee_count`) + 1
    LEFT JOIN `employee_pool` ep_origin_sort
        ON ep_origin_sort.`facility_id` = seeded.`origin_facility_id`
       AND ep_origin_sort.`department_type_id` = sr_origin_sort.`required_department_type_id`
       AND ep_origin_sort.`employee_rank` = MOD(seeded.`scenario_seed` + 3, ep_origin_sort.`employee_count`) + 1
    LEFT JOIN `employee_pool` ep_send
        ON ep_send.`facility_id` = seeded.`origin_facility_id`
       AND ep_send.`department_type_id` = sr_send.`required_department_type_id`
       AND ep_send.`employee_rank` = MOD(seeded.`scenario_seed` + 5, ep_send.`employee_count`) + 1
    LEFT JOIN `employee_pool` ep_arrive
        ON ep_arrive.`facility_id` = seeded.`destination_facility_id`
       AND ep_arrive.`department_type_id` = sr_arrive.`required_department_type_id`
       AND ep_arrive.`employee_rank` = MOD(seeded.`scenario_seed` + 7, ep_arrive.`employee_count`) + 1
    LEFT JOIN `employee_pool` ep_dest_sort
        ON ep_dest_sort.`facility_id` = seeded.`destination_facility_id`
       AND ep_dest_sort.`department_type_id` = sr_dest_sort.`required_department_type_id`
       AND ep_dest_sort.`employee_rank` = MOD(seeded.`scenario_seed` + 11, ep_dest_sort.`employee_count`) + 1
    LEFT JOIN `employee_pool` ep_ready
        ON ep_ready.`facility_id` = seeded.`destination_facility_id`
       AND ep_ready.`department_type_id` = sr_ready.`required_department_type_id`
       AND ep_ready.`employee_rank` = MOD(seeded.`scenario_seed` + 13, ep_ready.`employee_count`) + 1
    LEFT JOIN `employee_pool` ep_incident
        ON ep_incident.`facility_id` = CASE
            WHEN MOD(seeded.`scenario_seed`, 100) < 60 THEN seeded.`origin_facility_id`
            ELSE seeded.`destination_facility_id`
        END
       AND ep_incident.`department_type_id` = CASE
            WHEN MOD(seeded.`scenario_seed`, 100) < 18 THEN COALESCE(sr_recv.`required_department_type_id`, sr_origin_sort.`required_department_type_id`, sr_send.`required_department_type_id`)
            WHEN MOD(seeded.`scenario_seed`, 100) < 38 THEN COALESCE(sr_origin_sort.`required_department_type_id`, sr_recv.`required_department_type_id`, sr_send.`required_department_type_id`)
            WHEN MOD(seeded.`scenario_seed`, 100) < 60 THEN COALESCE(sr_send.`required_department_type_id`, sr_origin_sort.`required_department_type_id`, sr_recv.`required_department_type_id`)
            WHEN MOD(seeded.`scenario_seed`, 100) < 78 THEN COALESCE(sr_arrive.`required_department_type_id`, sr_dest_sort.`required_department_type_id`, sr_ready.`required_department_type_id`)
            WHEN MOD(seeded.`scenario_seed`, 100) < 90 THEN COALESCE(sr_dest_sort.`required_department_type_id`, sr_arrive.`required_department_type_id`, sr_ready.`required_department_type_id`)
            ELSE COALESCE(sr_ready.`required_department_type_id`, sr_dest_sort.`required_department_type_id`, sr_arrive.`required_department_type_id`)
        END
       AND ep_incident.`employee_rank` = MOD(seeded.`scenario_seed` + 17, ep_incident.`employee_count`) + 1
    LEFT JOIN `admin_reviewers` ar
        ON ar.`reviewer_rank` = MOD(seeded.`scenario_seed` + 19, ar.`reviewer_count`) + 1
    LEFT JOIN `incident_type` it
        ON it.`type_name` = CASE
            WHEN MOD(seeded.`scenario_seed`, 100) < 18 THEN 'Customer Complaint'
            WHEN MOD(seeded.`scenario_seed`, 100) < 38 THEN 'Damaged Package'
            WHEN MOD(seeded.`scenario_seed`, 100) < 60 THEN 'Lost Package'
            WHEN MOD(seeded.`scenario_seed`, 100) < 78 THEN 'Facility Issue'
            WHEN MOD(seeded.`scenario_seed`, 100) < 90 THEN 'Delayed Delivery'
            ELSE CASE seeded.`service_type_name`
                WHEN 'Delivery' THEN 'Delayed Delivery'
                WHEN 'Pickup' THEN 'Customer Complaint'
                ELSE 'Tracking Error'
            END
        END
    LEFT JOIN `incident_severity` sev
        ON sev.`severity_name` = CASE
            WHEN MOD(seeded.`scenario_seed` DIV 29, 100) < 44 THEN 'Low'
            WHEN MOD(seeded.`scenario_seed` DIV 29, 100) < 78 THEN 'Medium'
            WHEN MOD(seeded.`scenario_seed` DIV 29, 100) < 96 THEN 'High'
            ELSE 'Critical'
        END
    LEFT JOIN `incident_status` ist
        ON ist.`status_name` = CASE
            WHEN MOD(seeded.`scenario_seed` DIV 31, 100) < 20 THEN 'Open'
            WHEN MOD(seeded.`scenario_seed` DIV 31, 100) < 55 THEN 'Investigating'
            WHEN MOD(seeded.`scenario_seed` DIV 31, 100) < 85 THEN 'Resolved'
            ELSE 'Closed'
        END;

    SELECT COUNT(*) INTO v_source_pool_count
    FROM `pkg_interrupt_stage`
    WHERE `batch_id` = v_batch_id;

    IF v_source_pool_count = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No eligible source packages were staged for the batch.';
    END IF;

    /* Unique SmartLocker assignment per facility for READY_FOR_SERVICE scenarios. */
    WITH locker_candidates AS (
        SELECT
            ll.`facility_id`,
            sl.`locker_id`,
            ROW_NUMBER() OVER (
                PARTITION BY ll.`facility_id`
                ORDER BY sl.`locker_id`
            ) AS locker_rank
        FROM `lockerlocations` ll
        JOIN `smartlocker` sl
            ON sl.`locker_location_id` = ll.`locker_location_id`
        WHERE sl.`locker_status` = 'Available'
    ),
    locker_scenarios AS (
        SELECT
            s.`scenario_id`,
            s.`destination_facility_id`,
            ROW_NUMBER() OVER (
                PARTITION BY s.`destination_facility_id`
                ORDER BY s.`scenario_id`
            ) AS locker_rank
        FROM `pkg_interrupt_stage` s
        WHERE s.`batch_id` = v_batch_id
          AND s.`service_type_name` = 'SmartLocker'
          AND s.`interruption_phase` = 'READY_FOR_SERVICE'
    )
    UPDATE `pkg_interrupt_stage` s
    JOIN `locker_scenarios` ls
        ON ls.`scenario_id` = s.`scenario_id`
    LEFT JOIN `locker_candidates` lc
        ON lc.`facility_id` = ls.`destination_facility_id`
       AND lc.`locker_rank` = ls.`locker_rank`
    SET
        s.`selected_locker_id` = lc.`locker_id`,
        s.`locker_assignment_rank` = ls.`locker_rank`
    WHERE s.`batch_id` = v_batch_id;

    UPDATE `pkg_interrupt_stage` s
    LEFT JOIN `package_status` ps_delayed
        ON ps_delayed.`status_name` = 'Delayed'
    LEFT JOIN `package_status` ps_returned
        ON ps_returned.`status_name` = 'Returned'
    LEFT JOIN `package_status` ps_cancelled
        ON ps_cancelled.`status_name` = 'Cancelled'
    SET
        s.`mapped_package_status_id` = CASE s.`selected_incident_type_name`
            WHEN 'Delayed Delivery' THEN ps_delayed.`package_status_id`
            WHEN 'Returned Package' THEN ps_returned.`package_status_id`
            WHEN 'Cancelled Package' THEN ps_cancelled.`package_status_id`
            ELSE NULL
        END,
        s.`mapped_package_status_name` = CASE s.`selected_incident_type_name`
            WHEN 'Delayed Delivery' THEN ps_delayed.`status_name`
            WHEN 'Returned Package' THEN ps_returned.`status_name`
            WHEN 'Cancelled Package' THEN ps_cancelled.`status_name`
            ELSE NULL
        END
    WHERE s.`batch_id` = v_batch_id;

    UPDATE `pkg_interrupt_stage`
    SET `failure_reason` = NULLIF(CONCAT_WS(' | ',
        NULLIF(`failure_reason`, ''),
        CASE WHEN `selected_incident_type_id` IS NULL THEN 'Incident type lookup failed.' END,
        CASE WHEN `selected_severity_id` IS NULL THEN 'Incident severity lookup failed.' END,
        CASE WHEN `selected_incident_status_id` IS NULL THEN 'Incident status lookup failed.' END,
        CASE WHEN `origin_employee_id` IS NULL THEN 'Received At Facility employee could not be resolved.' END,
        CASE WHEN `origin_sort_employee_id` IS NULL AND `interruption_phase` IN ('ORIGIN_SORTED','SENT_FROM_ORIGIN','ARRIVED_AT_DESTINATION','DESTINATION_SORTED','READY_FOR_SERVICE') THEN 'Origin sort employee could not be resolved.' END,
        CASE WHEN `sent_origin_employee_id` IS NULL AND `interruption_phase` IN ('SENT_FROM_ORIGIN','ARRIVED_AT_DESTINATION','DESTINATION_SORTED','READY_FOR_SERVICE') THEN 'Origin send employee could not be resolved.' END,
        CASE WHEN `arrival_employee_id` IS NULL AND `interruption_phase` IN ('ARRIVED_AT_DESTINATION','DESTINATION_SORTED','READY_FOR_SERVICE') THEN 'Arrival employee could not be resolved.' END,
        CASE WHEN `destination_sort_employee_id` IS NULL AND `interruption_phase` IN ('DESTINATION_SORTED','READY_FOR_SERVICE') THEN 'Destination sort employee could not be resolved.' END,
        CASE WHEN `ready_employee_id` IS NULL AND `interruption_phase` = 'READY_FOR_SERVICE' THEN 'Ready-stage employee could not be resolved.' END,
        CASE WHEN `incident_facility_id` IS NULL THEN 'Incident facility could not be resolved for the interruption phase.' END,
        CASE WHEN `incident_employee_id` IS NULL THEN CONCAT('Incident-reporting employee could not be resolved at facility ', COALESCE(CAST(`incident_facility_id` AS CHAR), 'NULL'), '.') END,
        CASE WHEN `service_type_name` = 'SmartLocker' AND `interruption_phase` = 'READY_FOR_SERVICE' AND `selected_locker_id` IS NULL THEN 'No unique available SmartLocker locker could be assigned.' END
    ), '')
    WHERE `batch_id` = v_batch_id;

    UPDATE `pkg_interrupt_stage`
    SET
        `stage_status` = CASE
            WHEN `failure_reason` IS NOT NULL THEN 'FAILED'
            ELSE 'PLANNED'
        END
    WHERE `batch_id` = v_batch_id;

    SELECT COUNT(*) INTO v_planned_refund_count
    FROM `pkg_interrupt_stage`
    WHERE `batch_id` = v_batch_id
      AND `failure_reason` IS NULL;

    SET v_planned_refund_count = ROUND(v_planned_refund_count * p_incident_to_refund_rate, 0);

    UPDATE `pkg_interrupt_batch`
    SET `planned_refund_count` = v_planned_refund_count
    WHERE `batch_id` = v_batch_id;

    WITH ranked_refunds AS (
        SELECT
            s.`scenario_id`,
            ROW_NUMBER() OVER (
                ORDER BY s.`refund_priority_score` DESC, s.`scenario_seed` DESC, s.`scenario_id`
            ) AS refund_rank
        FROM `pkg_interrupt_stage` s
        WHERE s.`batch_id` = v_batch_id
          AND s.`failure_reason` IS NULL
    )
    UPDATE `pkg_interrupt_stage` s
    JOIN `ranked_refunds` rr
        ON rr.`scenario_id` = s.`scenario_id`
    SET s.`should_refund` = CASE WHEN rr.`refund_rank` <= v_planned_refund_count THEN 1 ELSE 0 END
    WHERE s.`batch_id` = v_batch_id;

    UPDATE `pkg_interrupt_stage`
    SET `refund_amount` = CASE
        WHEN `should_refund` = 1 THEN
            COALESCE(
                ROUND(
                    LEAST(
                        COALESCE(`eligible_refund_base_amount`, `source_actual_shipping_charge`, 10.00),
                        GREATEST(
                            1.00,
                            COALESCE(`eligible_refund_base_amount`, `source_actual_shipping_charge`, 10.00) *
                            CASE `selected_incident_type_name`
                                WHEN 'Lost Package' THEN 1.00
                                WHEN 'Damaged Package' THEN 0.70
                                WHEN 'Delayed Delivery' THEN 0.30
                                WHEN 'Tracking Error' THEN 0.18
                                WHEN 'Facility Issue' THEN 0.45
                                WHEN 'Customer Complaint' THEN 0.22
                                WHEN 'Returned Package' THEN 0.45
                                WHEN 'Cancelled Package' THEN 0.60
                                ELSE 0.20
                            END
                        )
                    ),
                    2
                ),
                1.00
            )
        ELSE NULL
    END
    WHERE `batch_id` = v_batch_id;

    UPDATE `pkg_interrupt_stage`
    SET `failure_reason` = NULLIF(CONCAT_WS(' | ',
        NULLIF(`failure_reason`, ''),
        CASE WHEN `should_refund` = 1 AND `selected_refund_status` IN ('Approved','Rejected','Cancelled','Paid') AND `refund_reviewer_employee_id` IS NULL THEN 'Refund review status was selected but no Administrative Office reviewer was available.' END
    ), '')
    WHERE `batch_id` = v_batch_id;

    UPDATE `pkg_interrupt_stage`
    SET `stage_status` = 'FAILED'
    WHERE `batch_id` = v_batch_id
      AND `failure_reason` IS NOT NULL;

    IF p_dry_run = 1 THEN
        UPDATE `pkg_interrupt_batch`
        SET
            `batch_status` = 'DRY_RUN_READY',
            `invalid_stage_count` = (
                SELECT COUNT(*) FROM `pkg_interrupt_stage`
                WHERE `batch_id` = v_batch_id AND `stage_status` = 'FAILED'
            ),
            `summary_message` = 'Dry run staged metadata only. No package, shippingdetails, package_movement, incident, or refund rows were inserted.'
        WHERE `batch_id` = v_batch_id;

        SELECT
            b.`batch_id`,
            b.`batch_status`,
            b.`dry_run_flag`,
            b.`route_mode`,
            b.`refund_metric_mode`,
            b.`planned_package_count`,
            b.`planned_refund_count`,
            b.`estimated_remaining_packages_needed`,
            b.`current_refund_record_rate_before`,
            b.`current_paid_refund_rate_before`,
            b.`current_approved_or_paid_refund_rate_before`,
            b.`summary_message`
        FROM `pkg_interrupt_batch` b
        WHERE b.`batch_id` = v_batch_id;

        SELECT
            s.`incident_facility_id`,
            s.`stage_status`,
            s.`service_type_name`,
            s.`interruption_phase`,
            ROUND(AVG(COALESCE(s.`eligible_refund_base_amount`, 0)), 2) AS `avg_eligible_refund_base_amount`,
            ROUND(AVG(COALESCE(s.`refund_amount`, 0)), 2) AS `avg_refund_amount_preview`,
            COUNT(*) AS `scenario_count`
        FROM `pkg_interrupt_stage` s
        WHERE s.`batch_id` = v_batch_id
        GROUP BY s.`incident_facility_id`, s.`stage_status`, s.`service_type_name`, s.`interruption_phase`
        ORDER BY s.`incident_facility_id`, s.`stage_status`, s.`service_type_name`, s.`interruption_phase`;

        LEAVE proc_main;
    END IF;

    OPEN cur_apply;

    read_loop: LOOP
        BEGIN
            DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_cursor_done = 1;
            FETCH cur_apply INTO v_scenario_id;
        END;

        IF v_cursor_done = 1 THEN
            LEAVE read_loop;
        END IF;

        SET v_row_failed = 0;
        SET v_row_error = NULL;
        SET v_generated_package_id = NULL;
        SET v_generated_package_movement_id = NULL;
        SET v_generated_incident_id = NULL;
        SET v_generated_refund_id = NULL;
        SET v_generated_locker_assignment_id = NULL;
        SET v_latest_facility_id = NULL;
        SET v_incident_facility_id = NULL;
        SET v_source_actual_shipping_charge = NULL;
        SET v_eligible_refund_base_amount = NULL;
        SET v_generated_actual_shipping_charge = NULL;
        SET v_actual_shipping_charge = NULL;
        SET v_refund_amount = NULL;
        SET v_apply_note = NULL;

        BEGIN
            DECLARE EXIT HANDLER FOR SQLEXCEPTION
            BEGIN
                GET DIAGNOSTICS CONDITION 1 v_row_error = MESSAGE_TEXT;
                SET v_row_failed = 1;
            END;

            SELECT
                s.`package_flow_type_id`,
                s.`package_flow_type_name`,
                s.`service_type_name`,
                s.`recipient_customer_id`,
                s.`sender_customer_id`,
                s.`sender_business_id`,
                s.`origin_facility_id`,
                s.`destination_facility_id`,
                s.`incident_facility_id`,
                s.`selected_locker_id`,
                s.`interruption_phase`,
                s.`source_actual_shipping_charge`,
                s.`eligible_refund_base_amount`,
                s.`source_contents`,
                s.`source_weight_oz`,
                s.`source_length_in`,
                s.`source_width_in`,
                s.`source_height_in`,
                s.`received_date`,
                s.`expected_delivery_date`,
                s.`origin_sort_timestamp`,
                s.`sent_origin_timestamp`,
                s.`arrival_timestamp`,
                s.`destination_sort_timestamp`,
                s.`ready_timestamp`,
                s.`incident_timestamp`,
                s.`origin_employee_id`,
                s.`origin_sort_employee_id`,
                s.`sent_origin_employee_id`,
                s.`arrival_employee_id`,
                s.`destination_sort_employee_id`,
                s.`ready_employee_id`,
                s.`incident_employee_id`,
                s.`refund_reviewer_employee_id`,
                s.`selected_incident_type_id`,
                s.`selected_incident_type_name`,
                s.`selected_severity_id`,
                s.`selected_severity_name`,
                s.`selected_incident_status_name`,
                s.`should_refund`,
                s.`refund_amount`,
                s.`selected_refund_status`,
                s.`selected_refund_reason`,
                s.`mapped_package_status_id`
            INTO
                v_package_flow_type_id,
                v_package_flow_type_name,
                v_service_type_name,
                v_recipient_customer_id,
                v_sender_customer_id,
                v_sender_business_id,
                v_origin_facility_id,
                v_destination_facility_id,
                v_incident_facility_id,
                v_selected_locker_id,
                v_interruption_phase,
                v_source_actual_shipping_charge,
                v_eligible_refund_base_amount,
                v_source_contents,
                v_source_weight_oz,
                v_source_length_in,
                v_source_width_in,
                v_source_height_in,
                v_received_date,
                v_expected_delivery_date,
                v_origin_sort_timestamp,
                v_sent_origin_timestamp,
                v_arrival_timestamp,
                v_destination_sort_timestamp,
                v_ready_timestamp,
                v_incident_timestamp,
                v_origin_employee_id,
                v_origin_sort_employee_id,
                v_sent_origin_employee_id,
                v_arrival_employee_id,
                v_destination_sort_employee_id,
                v_ready_employee_id,
                v_incident_employee_id,
                v_refund_reviewer_employee_id,
                v_selected_incident_type_id,
                v_selected_incident_type_name,
                v_selected_severity_id,
                v_selected_severity_name,
                v_selected_incident_status_name,
                v_should_refund,
                v_refund_amount,
                v_selected_refund_status,
                v_selected_refund_reason,
                v_mapped_package_status_id
            FROM `pkg_interrupt_stage` s
            WHERE s.`scenario_id` = v_scenario_id;

            IF v_package_flow_type_name = 'B2C' THEN
                CALL `pkg_init3_CreateB2CPackage`(
                    v_sender_business_id,
                    v_recipient_customer_id,
                    v_service_type_name,
                    LEFT(CONCAT(COALESCE(v_source_contents, 'Demo Parcel'), ' ', v_scenario_id), 30),
                    v_source_weight_oz,
                    v_source_length_in,
                    v_source_width_in,
                    v_source_height_in,
                    v_received_date,
                    v_expected_delivery_date,
                    v_origin_employee_id,
                    v_origin_facility_id,
                    v_destination_facility_id,
                    v_generated_package_id
                );
            ELSE
                CALL `pkg_init3_CreateP2PPackage`(
                    v_sender_customer_id,
                    v_recipient_customer_id,
                    v_service_type_name,
                    LEFT(CONCAT(COALESCE(v_source_contents, 'Demo Parcel'), ' ', v_scenario_id), 30),
                    v_source_weight_oz,
                    v_source_length_in,
                    v_source_width_in,
                    v_source_height_in,
                    v_received_date,
                    v_expected_delivery_date,
                    v_origin_employee_id,
                    v_origin_facility_id,
                    v_destination_facility_id,
                    v_generated_package_id
                );
            END IF;

            UPDATE `pkg_interrupt_stage`
            SET
                `generated_package_id` = v_generated_package_id,
                `generated_shippingdetails_package_id` = v_generated_package_id,
                `generated_route_plan_package_id` = v_generated_package_id,
                `stage_status` = 'GENERATED_PACKAGE'
            WHERE `scenario_id` = v_scenario_id;

            IF v_interruption_phase IN ('ORIGIN_SORTED', 'SENT_FROM_ORIGIN', 'ARRIVED_AT_DESTINATION', 'DESTINATION_SORTED', 'READY_FOR_SERVICE') THEN
                CALL `pkg_move_SortAtFacility`(
                    v_generated_package_id,
                    v_origin_facility_id,
                    v_origin_sort_employee_id,
                    v_origin_sort_timestamp,
                    CONCAT('Interrupted generator batch ', v_batch_id, ' origin sort.'),
                    v_generated_package_movement_id
                );
            END IF;

            IF v_interruption_phase IN ('SENT_FROM_ORIGIN', 'ARRIVED_AT_DESTINATION', 'DESTINATION_SORTED', 'READY_FOR_SERVICE') THEN
                IF v_route_mode = 'REALISTIC' THEN
                    CALL `SendToNextRecommendedFacility`(
                        v_generated_package_id,
                        v_sent_origin_employee_id,
                        v_sent_origin_timestamp,
                        CONCAT('Interrupted generator batch ', v_batch_id, ' recommended send.'),
                        v_generated_package_movement_id,
                        v_origin_facility_id,
                        v_destination_facility_id,
                        v_apply_note
                    );
                ELSE
                    CALL `pkg_move_SendToFacility`(
                        v_generated_package_id,
                        v_origin_facility_id,
                        v_destination_facility_id,
                        v_sent_origin_employee_id,
                        v_sent_origin_timestamp,
                        CONCAT('Interrupted generator batch ', v_batch_id, ' direct send.'),
                        v_generated_package_movement_id
                    );
                END IF;
                UPDATE `pkg_interrupt_stage`
                SET `stage_status` = 'MOVED'
                WHERE `scenario_id` = v_scenario_id;
            END IF;

            IF v_interruption_phase IN ('ARRIVED_AT_DESTINATION', 'DESTINATION_SORTED', 'READY_FOR_SERVICE') THEN
                CALL `pkg_move_ArriveAtFacility`(
                    v_generated_package_id,
                    v_origin_facility_id,
                    v_destination_facility_id,
                    v_arrival_employee_id,
                    v_arrival_timestamp,
                    CONCAT('Interrupted generator batch ', v_batch_id, ' arrival.'),
                    v_generated_package_movement_id
                );
            END IF;

            IF v_interruption_phase IN ('DESTINATION_SORTED', 'READY_FOR_SERVICE') THEN
                CALL `pkg_move_SortAtFacility`(
                    v_generated_package_id,
                    v_destination_facility_id,
                    v_destination_sort_employee_id,
                    v_destination_sort_timestamp,
                    CONCAT('Interrupted generator batch ', v_batch_id, ' destination sort.'),
                    v_generated_package_movement_id
                );
            END IF;

            IF v_interruption_phase = 'READY_FOR_SERVICE' THEN
                IF v_service_type_name = 'Delivery' THEN
                    CALL `pkg_move_ReleaseForDelivery`(
                        v_generated_package_id,
                        v_destination_facility_id,
                        v_ready_employee_id,
                        v_ready_timestamp,
                        CONCAT('Interrupted generator batch ', v_batch_id, ' out for delivery.'),
                        v_generated_package_movement_id
                    );
                ELSEIF v_service_type_name = 'Pickup' THEN
                    CALL `pkg_move_MarkReadyForPickup`(
                        v_generated_package_id,
                        v_destination_facility_id,
                        v_ready_employee_id,
                        v_ready_timestamp,
                        CONCAT('Interrupted generator batch ', v_batch_id, ' ready for pickup.'),
                        v_generated_package_movement_id
                    );
                ELSE
                    CALL `pkg_move_PlaceInSmartLocker`(
                        v_generated_package_id,
                        v_selected_locker_id,
                        v_ready_employee_id,
                        v_ready_timestamp,
                        DATE_ADD(v_ready_timestamp, INTERVAL 3 DAY),
                        CONCAT('Interrupted generator batch ', v_batch_id, ' placed in SmartLocker.'),
                        v_generated_locker_assignment_id,
                        v_generated_package_movement_id
                    );
                END IF;
            END IF;

            CALL `pkg_move_GetCurrentFacility`(
                v_generated_package_id,
                v_current_facility_id,
                v_latest_movement_id,
                v_latest_event_type_name,
                v_latest_status_name,
                v_latest_event_timestamp,
                v_is_in_transit,
                v_open_from_facility_id,
                v_open_to_facility_id
            );

            SET v_latest_facility_id = CASE
                WHEN v_is_in_transit = 1 THEN v_open_from_facility_id
                ELSE v_current_facility_id
            END;

            CALL `pkg_exception_ReportIncident`(
                v_incident_employee_id,
                v_generated_package_id,
                v_latest_movement_id,
                v_selected_incident_type_id,
                v_selected_severity_id,
                LEFT(CONCAT('Generated interruption ', v_interruption_phase, ' for batch ', v_batch_id, '.'), 255),
                v_incident_timestamp,
                v_recipient_customer_id,
                v_incident_facility_id,
                v_generated_incident_id
            );

            UPDATE `pkg_interrupt_stage`
            SET
                `generated_package_movement_id` = v_latest_movement_id,
                `generated_incident_id` = v_generated_incident_id,
                `latest_facility_id` = v_latest_facility_id,
                `current_facility_id` = v_current_facility_id,
                `stage_status` = 'INCIDENT_CREATED'
            WHERE `scenario_id` = v_scenario_id;

            IF v_selected_incident_status_name = 'Investigating' THEN
                CALL `pkg_exception_UpdateIncidentStatus`(v_generated_incident_id, 'Investigating', NULL, NULL);
            ELSEIF v_selected_incident_status_name = 'Resolved' THEN
                CALL `pkg_exception_UpdateIncidentStatus`(v_generated_incident_id, 'Investigating', NULL, NULL);
                CALL `pkg_exception_UpdateIncidentStatus`(
                    v_generated_incident_id,
                    'Resolved',
                    v_incident_employee_id,
                    LEFT(CONCAT('Generator batch ', v_batch_id, ' resolved the incident.'), 255)
                );
            ELSEIF v_selected_incident_status_name = 'Closed' THEN
                CALL `pkg_exception_UpdateIncidentStatus`(v_generated_incident_id, 'Investigating', NULL, NULL);
                CALL `pkg_exception_UpdateIncidentStatus`(
                    v_generated_incident_id,
                    'Resolved',
                    v_incident_employee_id,
                    LEFT(CONCAT('Generator batch ', v_batch_id, ' resolved the incident.'), 255)
                );
                CALL `pkg_exception_UpdateIncidentStatus`(
                    v_generated_incident_id,
                    'Closed',
                    v_incident_employee_id,
                    LEFT(CONCAT('Generator batch ', v_batch_id, ' closed the incident.'), 255)
                );
            END IF;

            IF v_mapped_package_status_id IS NOT NULL THEN
                UPDATE `package`
                SET `package_status_id` = v_mapped_package_status_id
                WHERE `package_id` = v_generated_package_id;
            END IF;

            IF v_should_refund = 1 THEN
                SELECT MAX(`actual_shipping_charge`)
                INTO v_generated_actual_shipping_charge
                FROM `shipping_cost`
                WHERE `package_id` = v_generated_package_id;

                SET v_actual_shipping_charge = COALESCE(
                    v_generated_actual_shipping_charge,
                    v_source_actual_shipping_charge,
                    v_eligible_refund_base_amount,
                    CASE
                        WHEN COALESCE(v_refund_amount, 0) > 0 THEN v_refund_amount
                        ELSE NULL
                    END,
                    10.00
                );

                SET v_refund_factor = CASE v_selected_incident_type_name
                    WHEN 'Lost Package' THEN 1.00
                    WHEN 'Damaged Package' THEN 0.70
                    WHEN 'Delayed Delivery' THEN 0.30
                    WHEN 'Tracking Error' THEN 0.18
                    WHEN 'Facility Issue' THEN 0.45
                    WHEN 'Customer Complaint' THEN 0.22
                    WHEN 'Returned Package' THEN 0.45
                    WHEN 'Cancelled Package' THEN 0.60
                    ELSE 0.20
                END;

                SET v_eligible_refund_base_amount = COALESCE(v_actual_shipping_charge, v_eligible_refund_base_amount, 10.00);
                SET v_refund_amount = COALESCE(
                    ROUND(
                        LEAST(
                            v_eligible_refund_base_amount,
                            GREATEST(1.00, v_eligible_refund_base_amount * v_refund_factor)
                        ),
                        2
                    ),
                    1.00
                );

                CALL `pkg_refund_RequestRefundForIncident`(
                    v_generated_incident_id,
                    v_recipient_customer_id,
                    v_refund_amount,
                    v_selected_refund_reason,
                    LEFT(CONCAT('Generated refund from interrupted batch ', v_batch_id, '.'), 255),
                    v_generated_refund_id
                );

                UPDATE `pkg_interrupt_stage`
                SET
                    `generated_refund_id` = v_generated_refund_id,
                    `eligible_refund_base_amount` = v_eligible_refund_base_amount,
                    `refund_amount` = v_refund_amount,
                    `stage_status` = 'REFUND_CREATED'
                WHERE `scenario_id` = v_scenario_id;

                IF v_selected_refund_status = 'Approved' THEN
                    CALL `pkg_refund_ReviewRefund`(
                        v_generated_refund_id,
                        'Approved',
                        v_refund_reviewer_employee_id,
                        LEFT(CONCAT('Generator batch ', v_batch_id, ' approved the refund.'), 255)
                    );
                ELSEIF v_selected_refund_status = 'Rejected' THEN
                    CALL `pkg_refund_ReviewRefund`(
                        v_generated_refund_id,
                        'Rejected',
                        v_refund_reviewer_employee_id,
                        LEFT(CONCAT('Generator batch ', v_batch_id, ' rejected the refund.'), 255)
                    );
                ELSEIF v_selected_refund_status = 'Cancelled' THEN
                    CALL `pkg_refund_ReviewRefund`(
                        v_generated_refund_id,
                        'Cancelled',
                        v_refund_reviewer_employee_id,
                        LEFT(CONCAT('Generator batch ', v_batch_id, ' cancelled the refund.'), 255)
                    );
                ELSEIF v_selected_refund_status = 'Paid' THEN
                    CALL `pkg_refund_ReviewRefund`(
                        v_generated_refund_id,
                        'Approved',
                        v_refund_reviewer_employee_id,
                        LEFT(CONCAT('Generator batch ', v_batch_id, ' approved the refund prior to payment.'), 255)
                    );
                    CALL `pkg_refund_MarkRefundPaid`(
                        v_generated_refund_id,
                        LEFT(CONCAT('Generator batch ', v_batch_id, ' paid the refund.'), 255)
                    );
                END IF;
            END IF;

            UPDATE `pkg_interrupt_stage`
            SET
                `generated_package_id` = v_generated_package_id,
                `generated_shippingdetails_package_id` = v_generated_package_id,
                `generated_route_plan_package_id` = v_generated_package_id,
                `generated_package_movement_id` = v_latest_movement_id,
                `generated_incident_id` = v_generated_incident_id,
                `generated_refund_id` = v_generated_refund_id,
                `generated_locker_assignment_id` = v_generated_locker_assignment_id,
                `current_facility_id` = v_current_facility_id,
                `latest_facility_id` = v_latest_facility_id,
                `stage_status` = 'COMPLETED'
            WHERE `scenario_id` = v_scenario_id;
        END;

        IF v_row_failed = 1 THEN
            UPDATE `pkg_interrupt_stage`
            SET
                `generated_package_id` = COALESCE(`generated_package_id`, v_generated_package_id),
                `generated_shippingdetails_package_id` = COALESCE(`generated_shippingdetails_package_id`, v_generated_package_id),
                `generated_route_plan_package_id` = COALESCE(`generated_route_plan_package_id`, v_generated_package_id),
                `generated_package_movement_id` = COALESCE(v_latest_movement_id, `generated_package_movement_id`),
                `generated_incident_id` = COALESCE(v_generated_incident_id, `generated_incident_id`),
                `generated_refund_id` = COALESCE(v_generated_refund_id, `generated_refund_id`),
                `generated_locker_assignment_id` = COALESCE(v_generated_locker_assignment_id, `generated_locker_assignment_id`),
                `current_facility_id` = COALESCE(v_current_facility_id, `current_facility_id`),
                `latest_facility_id` = COALESCE(v_latest_facility_id, `latest_facility_id`),
                `stage_status` = 'FAILED',
                `review_status` = 'REQUIRES_REVIEW',
                `failure_reason` = LEFT(CONCAT_WS(' | ', `failure_reason`, COALESCE(v_row_error, 'Unknown apply failure.')), 1000)
            WHERE `scenario_id` = v_scenario_id;
        END IF;
    END LOOP;

    CLOSE cur_apply;

    SELECT COUNT(*) INTO v_invalid_stage_count
    FROM `pkg_interrupt_stage`
    WHERE `batch_id` = v_batch_id
      AND `stage_status` = 'FAILED';

    SELECT COUNT(*) INTO v_failed_stage_count
    FROM `pkg_interrupt_stage`
    WHERE `batch_id` = v_batch_id
      AND `generated_package_id` IS NOT NULL
      AND `generated_incident_id` IS NULL;

    SELECT COUNT(*) INTO v_applied_package_count
    FROM `pkg_interrupt_stage`
    WHERE `batch_id` = v_batch_id
      AND `generated_package_id` IS NOT NULL;

    SELECT COUNT(*) INTO v_applied_incident_count
    FROM `pkg_interrupt_stage`
    WHERE `batch_id` = v_batch_id
      AND `generated_incident_id` IS NOT NULL;

    SELECT COUNT(*) INTO v_applied_refund_count
    FROM `pkg_interrupt_stage`
    WHERE `batch_id` = v_batch_id
      AND `generated_refund_id` IS NOT NULL;

    SELECT COUNT(*) INTO v_total_packages_before FROM `package`;
    SELECT COUNT(*) INTO v_total_incidents_before FROM `incident`;
    SELECT COUNT(*) INTO v_total_refunds_before FROM `refunds`;
    SELECT COUNT(*) INTO v_total_paid_refunds_before FROM `refunds` WHERE `refund_status` = 'Paid';
    SELECT COUNT(*) INTO v_total_approved_or_paid_refunds_before FROM `refunds` WHERE `refund_status` IN ('Approved', 'Paid');

    UPDATE `pkg_interrupt_batch`
    SET
        `batch_status` = CASE
            WHEN v_invalid_stage_count > 0 THEN 'COMPLETED_WITH_ERRORS'
            ELSE 'COMPLETED'
        END,
        `current_total_packages_after` = v_total_packages_before,
        `current_total_incidents_after` = v_total_incidents_before,
        `current_total_refund_records_after` = v_total_refunds_before,
        `current_total_paid_refunds_after` = v_total_paid_refunds_before,
        `current_total_approved_or_paid_refunds_after` = v_total_approved_or_paid_refunds_before,
        `final_refund_record_rate` = v_total_refunds_before / v_total_packages_before,
        `final_paid_refund_rate` = v_total_paid_refunds_before / v_total_packages_before,
        `final_approved_or_paid_refund_rate` = v_total_approved_or_paid_refunds_before / v_total_packages_before,
        `applied_package_count` = v_applied_package_count,
        `applied_incident_count` = v_applied_incident_count,
        `applied_refund_count` = v_applied_refund_count,
        `invalid_stage_count` = v_invalid_stage_count,
        `failed_stage_count` = v_failed_stage_count,
        `summary_message` = LEFT(CONCAT(
            'Batch ', v_batch_id,
            ' applied ', v_applied_package_count, ' packages, ',
            v_applied_incident_count, ' incidents, and ',
            v_applied_refund_count, ' refunds. Recommended next real batch size remains 100 to 250 until failures are zero or understood.'
        ), 1000)
    WHERE `batch_id` = v_batch_id;

    SELECT
        b.`batch_id`,
        b.`batch_status`,
        b.`dry_run_flag`,
        b.`route_mode`,
        b.`refund_metric_mode`,
        b.`planned_package_count`,
        b.`planned_refund_count`,
        b.`estimated_remaining_packages_needed`,
        b.`current_refund_record_rate_before`,
        b.`current_paid_refund_rate_before`,
        b.`current_approved_or_paid_refund_rate_before`,
        b.`final_refund_record_rate`,
        b.`final_paid_refund_rate`,
        b.`final_approved_or_paid_refund_rate`,
        b.`invalid_stage_count`,
        b.`failed_stage_count`,
        b.`summary_message`
    FROM `pkg_interrupt_batch` b
    WHERE b.`batch_id` = v_batch_id;
END $$

CREATE PROCEDURE `pkg_incident_GenerateInterruptedPackageScenarios`(
    IN p_target_refund_rate DECIMAL(10,6),
    IN p_min_refund_rate DECIMAL(10,6),
    IN p_max_refund_rate DECIMAL(10,6),
    IN p_incident_to_refund_rate DECIMAL(10,6),
    IN p_batch_size INT,
    IN p_dry_run TINYINT
)
BEGIN
    CALL `pkg_incident_GenerateInterruptedPackageScenariosEx`(
        p_target_refund_rate,
        p_min_refund_rate,
        p_max_refund_rate,
        p_incident_to_refund_rate,
        p_batch_size,
        p_dry_run,
        'SIMPLE',
        'refund_record_rate',
        0
    );
END $$

DELIMITER ;
