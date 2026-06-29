-- Rebuild Power BI-facing views so exposed binary surrogate keys are projected as
-- uppercase HEX strings that Power BI can read safely.
-- Base OLTP tables, constraints, triggers, procedures, and indexes are not modified.
-- Internal joins remain on raw binary columns except where UNHEX(...) is required
-- to preserve joins against helper views that now expose HEX strings.

USE `postal_bi_system`;

-- Converted binary columns: package_id, recipient_customer_id, sender_customer_id, sender_business_id
CREATE OR REPLACE VIEW `dim_package` AS
SELECT
    CAST(HEX(`p`.`package_id`) AS CHAR(32)) AS `package_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `recipient_customer_id`,
    `p`.`package_flow_type_id` AS `package_flow_type_id`,
    `pft`.`package_flow_type_name` AS `package_flow_type_name`,
    CAST(HEX(`p`.`sender_customer_id`) AS CHAR(32)) AS `sender_customer_id`,
    CAST(HEX(`p`.`sender_business_id`) AS CHAR(32)) AS `sender_business_id`,
    `p`.`service_type_id` AS `service_type_id`,
    `p`.`package_status_id` AS `package_status_id`,
    `p`.`received_date` AS `received_date`
FROM `package` `p`
JOIN `package_flow_type` `pft`
    ON `pft`.`package_flow_type_id` = `p`.`package_flow_type_id`;

-- Converted binary columns: package_id_hex, package_id, recipient_customer_id_hex, recipient_customer_id, sender_customer_id_hex, sender_customer_id, sender_business_id_hex, sender_business_id
CREATE OR REPLACE VIEW `vw_package_id_hex_lookup` AS
SELECT
    CAST(HEX(`p`.`package_id`) AS CHAR(32)) AS `package_id_hex`,
    CAST(HEX(`p`.`package_id`) AS CHAR(32)) AS `package_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `recipient_customer_id_hex`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `recipient_customer_id`,
    `p`.`package_flow_type_id` AS `package_flow_type_id`,
    `pft`.`package_flow_type_name` AS `package_flow_type_name`,
    CAST(HEX(`p`.`sender_customer_id`) AS CHAR(32)) AS `sender_customer_id_hex`,
    CAST(HEX(`p`.`sender_customer_id`) AS CHAR(32)) AS `sender_customer_id`,
    CAST(HEX(`p`.`sender_business_id`) AS CHAR(32)) AS `sender_business_id_hex`,
    CAST(HEX(`p`.`sender_business_id`) AS CHAR(32)) AS `sender_business_id`,
    `p`.`package_status_id` AS `package_status_id`,
    `p`.`service_type_id` AS `service_type_id`,
    `p`.`received_date` AS `received_date`
FROM `package` `p`
JOIN `package_flow_type` `pft`
    ON `pft`.`package_flow_type_id` = `p`.`package_flow_type_id`;

-- Converted binary columns: customer_id, package_id
CREATE OR REPLACE VIEW `vw_locker_occupancy` AS
SELECT
    `sl`.`locker_id` AS `locker_id`,
    `ll`.`locker_location_id` AS `locker_location_id`,
    `ll`.`location_name` AS `location_name`,
    `sl`.`locker_status` AS `locker_status`,
    `la`.`locker_assignment_id` AS `locker_assignment_id`,
    CAST(HEX(`la`.`customer_id`) AS CHAR(32)) AS `customer_id`,
    CONCAT(`c`.`first_name`, ' ', `c`.`last_name`) AS `customer_name`,
    CAST(HEX(`ptl`.`package_id`) AS CHAR(32)) AS `package_id`,
    `la`.`assigned_at` AS `assigned_at`,
    `la`.`expires_at` AS `expires_at`,
    `la`.`retrieved_at` AS `retrieved_at`,
    CASE
        WHEN `la`.`locker_assignment_id` IS NOT NULL
             AND `la`.`expires_at` IS NOT NULL
             AND `la`.`expires_at` <= NOW()
            THEN 1
        ELSE 0
    END AS `is_expired`
FROM `smartlocker` `sl`
LEFT JOIN `lockerlocations` `ll`
    ON `sl`.`locker_location_id` = `ll`.`locker_location_id`
LEFT JOIN `lockerassignment` `la`
    ON `sl`.`locker_id` = `la`.`locker_id`
   AND `la`.`retrieved_at` IS NULL
LEFT JOIN `customer` `c`
    ON `la`.`customer_id` = `c`.`customer_id`
LEFT JOIN `package_to_locker` `ptl`
    ON `la`.`locker_assignment_id` = `ptl`.`locker_assignment_id`;

-- Converted binary columns: package_id, customer_id
CREATE OR REPLACE VIEW `fact_incident` AS
SELECT
    `i`.`incident_id` AS `incident_id`,
    CAST(HEX(`i`.`package_id`) AS CHAR(32)) AS `package_id`,
    CAST(HEX(`i`.`customer_id`) AS CHAR(32)) AS `customer_id`,
    `c`.`territory_id` AS `customer_territory_id`,
    `i`.`reported_by_employee_id` AS `reported_by_employee_id`,
    `ef`.`territory_id` AS `employee_territory_id`,
    `i`.`facility_id` AS `facility_id`,
    `inf`.`territory_id` AS `facility_territory_id`,
    `i`.`package_movement_id` AS `package_movement_id`,
    `i`.`incident_type_id` AS `incident_type_id`,
    `i`.`incident_severity_id` AS `incident_severity_id`,
    `i`.`incident_status_id` AS `incident_status_id`,
    `i`.`incident_date` AS `incident_datetime`,
    1 AS `incident_count`
FROM `incident` `i`
LEFT JOIN `customer` `c`
    ON `c`.`customer_id` = `i`.`customer_id`
LEFT JOIN `employee` `e`
    ON `e`.`employee_id` = `i`.`reported_by_employee_id`
LEFT JOIN `departments` `d`
    ON `d`.`department_id` = `e`.`department_id`
LEFT JOIN `facility` `ef`
    ON `ef`.`facility_id` = `d`.`facility_id`
LEFT JOIN `facility` `inf`
    ON `inf`.`facility_id` = `i`.`facility_id`;

-- Converted binary columns: package_id
CREATE OR REPLACE VIEW `v_package_effective_status` AS
SELECT
    CAST(HEX(`p`.`package_id`) AS CHAR(32)) AS `package_id`,
    `ops`.`package_status_id` AS `operational_package_status_id`,
    `ops`.`status_name` AS `operational_package_status_name`,
    `ops`.`is_final_status` AS `operational_is_final_status`,
    CASE
        WHEN `ops`.`is_final_status` = 1 THEN `ops`.`package_status_id`
        WHEN COALESCE(`inc`.`open_blocking_incident_count`, 0) > 0 THEN `delayed_status`.`package_status_id`
        ELSE `ops`.`package_status_id`
    END AS `effective_package_status_id`,
    CASE
        WHEN `ops`.`is_final_status` = 1 THEN `ops`.`status_name`
        WHEN COALESCE(`inc`.`open_blocking_incident_count`, 0) > 0 THEN `delayed_status`.`status_name`
        ELSE `ops`.`status_name`
    END AS `effective_package_status_name`,
    CASE
        WHEN COALESCE(`inc`.`open_incident_count`, 0) > 0 THEN 1
        ELSE 0
    END AS `has_open_incident`,
    CASE
        WHEN `ops`.`is_final_status` = 0
             AND COALESCE(`inc`.`open_blocking_incident_count`, 0) > 0
            THEN 1
        ELSE 0
    END AS `has_open_blocking_incident`,
    COALESCE(`inc`.`open_incident_count`, 0) AS `open_incident_count`,
    COALESCE(`inc`.`open_blocking_incident_count`, 0) AS `open_blocking_incident_count`
FROM `package` `p`
JOIN `package_status` `ops`
    ON `ops`.`package_status_id` = `p`.`package_status_id`
LEFT JOIN `package_status` `delayed_status`
    ON `delayed_status`.`status_name` = 'Delayed'
LEFT JOIN (
    SELECT
        `i`.`package_id` AS `package_id`,
        COUNT(0) AS `open_incident_count`,
        SUM(CASE
            WHEN COALESCE(`it`.`blocks_package_movement`, 1) = 1 THEN 1
            ELSE 0
        END) AS `open_blocking_incident_count`
    FROM `incident` `i`
    JOIN `incident_status` `ist`
        ON `ist`.`incident_status_id` = `i`.`incident_status_id`
    JOIN `incident_type` `it`
        ON `it`.`incident_type_id` = `i`.`incident_type_id`
    WHERE `i`.`package_id` IS NOT NULL
      AND `ist`.`is_closed_status` = 0
    GROUP BY `i`.`package_id`
) `inc`
    ON `inc`.`package_id` = `p`.`package_id`;

-- Converted binary columns: package_id
CREATE OR REPLACE VIEW `vw_package_incident_delay_summary` AS
SELECT
    `ves`.`package_id` AS `package_id`,
    `ves`.`operational_package_status_id` AS `operational_package_status_id`,
    `ves`.`operational_package_status_name` AS `operational_package_status_name`,
    `ves`.`effective_package_status_id` AS `effective_package_status_id`,
    `ves`.`effective_package_status_name` AS `effective_package_status_name`,
    `ves`.`open_incident_count` AS `open_incident_count`,
    `ves`.`open_blocking_incident_count` AS `open_blocking_incident_count`,
    MIN(`i`.`incident_date`) AS `oldest_open_blocking_incident_at`,
    MAX(`i`.`incident_date`) AS `latest_open_blocking_incident_at`
FROM `v_package_effective_status` `ves`
LEFT JOIN `incident` `i`
    ON `i`.`package_id` = UNHEX(`ves`.`package_id`)
LEFT JOIN `incident_status` `ist`
    ON `ist`.`incident_status_id` = `i`.`incident_status_id`
LEFT JOIN `incident_type` `it`
    ON `it`.`incident_type_id` = `i`.`incident_type_id`
   AND COALESCE(`it`.`blocks_package_movement`, 1) = 1
WHERE `ves`.`open_blocking_incident_count` > 0
  AND `ist`.`is_closed_status` = 0
  AND `it`.`incident_type_id` IS NOT NULL
GROUP BY
    `ves`.`package_id`,
    `ves`.`operational_package_status_id`,
    `ves`.`operational_package_status_name`,
    `ves`.`effective_package_status_id`,
    `ves`.`effective_package_status_name`,
    `ves`.`open_incident_count`,
    `ves`.`open_blocking_incident_count`;

-- Converted binary columns: package_id, recipient_customer_id, sender_customer_id, sender_business_id
CREATE OR REPLACE VIEW `vw_package_overview` AS
SELECT
    CAST(HEX(`p`.`package_id`) AS CHAR(32)) AS `package_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `recipient_customer_id`,
    TRIM(CONCAT(`c`.`first_name`, ' ', `c`.`last_name`)) AS `recipient_customer_name`,
    `c`.`email` AS `recipient_customer_email`,
    `pft`.`package_flow_type_name` AS `package_flow_type_name`,
    CAST(HEX(`p`.`sender_customer_id`) AS CHAR(32)) AS `sender_customer_id`,
    TRIM(CONCAT(`sc`.`first_name`, ' ', `sc`.`last_name`)) AS `sender_customer_name`,
    CAST(HEX(`p`.`sender_business_id`) AS CHAR(32)) AS `sender_business_id`,
    `b`.`business_name` AS `sender_business_name`,
    `vpes`.`effective_package_status_name` AS `package_status`,
    `vpes`.`operational_package_status_id` AS `operational_package_status_id`,
    `vpes`.`operational_package_status_name` AS `operational_status_name`,
    `vpes`.`effective_package_status_id` AS `effective_package_status_id`,
    `vpes`.`effective_package_status_name` AS `effective_status_name`,
    `vpes`.`has_open_incident` AS `has_open_incident`,
    `vpes`.`has_open_blocking_incident` AS `has_open_blocking_incident`,
    `vpes`.`open_incident_count` AS `open_incident_count`,
    `vpes`.`open_blocking_incident_count` AS `open_blocking_incident_count`,
    `st`.`service_type_name` AS `service_type_name`,
    `p`.`received_date` AS `received_date`,
    `p`.`contents` AS `contents`,
    `p`.`weight_oz` AS `weight_oz`,
    `p`.`length_in` AS `length_in`,
    `p`.`width_in` AS `width_in`,
    `p`.`height_in` AS `height_in`,
    `p`.`created_at` AS `created_at`,
    `p`.`updated_at` AS `updated_at`
FROM `package` `p`
JOIN `customer` `c`
    ON `c`.`customer_id` = `p`.`recipient_customer_id`
JOIN `package_flow_type` `pft`
    ON `pft`.`package_flow_type_id` = `p`.`package_flow_type_id`
LEFT JOIN `service_type` `st`
    ON `st`.`service_type_id` = `p`.`service_type_id`
LEFT JOIN `customer` `sc`
    ON `sc`.`customer_id` = `p`.`sender_customer_id`
LEFT JOIN `business` `b`
    ON `b`.`business_id` = `p`.`sender_business_id`
LEFT JOIN `v_package_effective_status` `vpes`
    ON UNHEX(`vpes`.`package_id`) = `p`.`package_id`;

-- Converted binary columns: package_id, recipient_customer_id, sender_customer_id, sender_business_id
CREATE OR REPLACE VIEW `vw_package_revenue` AS
SELECT
    CAST(HEX(`p`.`package_id`) AS CHAR(32)) AS `package_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `recipient_customer_id`,
    TRIM(CONCAT(`c`.`first_name`, ' ', `c`.`last_name`)) AS `recipient_customer_name`,
    `pft`.`package_flow_type_name` AS `package_flow_type_name`,
    CAST(HEX(`p`.`sender_customer_id`) AS CHAR(32)) AS `sender_customer_id`,
    TRIM(CONCAT(`scust`.`first_name`, ' ', `scust`.`last_name`)) AS `sender_customer_name`,
    CAST(HEX(`p`.`sender_business_id`) AS CHAR(32)) AS `sender_business_id`,
    `b`.`business_name` AS `sender_business_name`,
    `p`.`service_type_id` AS `service_type_id`,
    `st`.`service_type_name` AS `service_type_name`,
    `vpes`.`operational_package_status_id` AS `package_status_id`,
    `vpes`.`effective_package_status_name` AS `package_status`,
    `vpes`.`operational_package_status_id` AS `operational_package_status_id`,
    `vpes`.`operational_package_status_name` AS `operational_status_name`,
    `vpes`.`effective_package_status_id` AS `effective_package_status_id`,
    `vpes`.`effective_package_status_name` AS `effective_status_name`,
    `vpes`.`has_open_incident` AS `has_open_incident`,
    `vpes`.`has_open_blocking_incident` AS `has_open_blocking_incident`,
    `vpes`.`open_incident_count` AS `open_incident_count`,
    `vpes`.`open_blocking_incident_count` AS `open_blocking_incident_count`,
    `p`.`received_date` AS `received_date`,
    `sd`.`expected_delivery_date` AS `expected_delivery_date`,
    `sd`.`delivered_date` AS `delivered_date`,
    `ship_cost`.`actual_shipping_charge` AS `actual_shipping_charge`,
    `ship_cost`.`charge_source` AS `charge_source`,
    `ship_cost`.`charge_recorded_at` AS `charge_recorded_at`
FROM `package` `p`
JOIN `customer` `c`
    ON `c`.`customer_id` = `p`.`recipient_customer_id`
JOIN `package_flow_type` `pft`
    ON `pft`.`package_flow_type_id` = `p`.`package_flow_type_id`
LEFT JOIN `customer` `scust`
    ON `scust`.`customer_id` = `p`.`sender_customer_id`
LEFT JOIN `business` `b`
    ON `b`.`business_id` = `p`.`sender_business_id`
LEFT JOIN `service_type` `st`
    ON `st`.`service_type_id` = `p`.`service_type_id`
LEFT JOIN `shippingdetails` `sd`
    ON `sd`.`package_id` = `p`.`package_id`
LEFT JOIN `shipping_cost` `ship_cost`
    ON `ship_cost`.`package_id` = `p`.`package_id`
LEFT JOIN `v_package_effective_status` `vpes`
    ON UNHEX(`vpes`.`package_id`) = `p`.`package_id`;

-- Converted binary columns: package_id, customer_id, recipient_customer_id, sender_customer_id, sender_business_id
CREATE OR REPLACE VIEW `fact_shipping_revenue` AS
SELECT
    CAST(HEX(`sc`.`package_id`) AS CHAR(32)) AS `package_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `customer_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `recipient_customer_id`,
    `p`.`package_flow_type_id` AS `package_flow_type_id`,
    `pft`.`package_flow_type_name` AS `package_flow_type_name`,
    CAST(HEX(`p`.`sender_customer_id`) AS CHAR(32)) AS `sender_customer_id`,
    CAST(HEX(`p`.`sender_business_id`) AS CHAR(32)) AS `sender_business_id`,
    `c`.`territory_id` AS `customer_territory_id`,
    `p`.`service_type_id` AS `service_type_id`,
    `vpes`.`operational_package_status_id` AS `package_status_id`,
    `vpes`.`operational_package_status_id` AS `operational_package_status_id`,
    `vpes`.`operational_package_status_name` AS `operational_status_name`,
    `vpes`.`effective_package_status_id` AS `effective_package_status_id`,
    `vpes`.`effective_package_status_name` AS `effective_status_name`,
    `vpes`.`has_open_incident` AS `has_open_incident`,
    `vpes`.`has_open_blocking_incident` AS `has_open_blocking_incident`,
    `vpes`.`open_incident_count` AS `open_incident_count`,
    `vpes`.`open_blocking_incident_count` AS `open_blocking_incident_count`,
    `p`.`received_date` AS `revenue_datetime`,
    `sc`.`actual_shipping_charge` AS `gross_shipping_revenue`,
    `sc`.`material_cost` AS `material_cost`,
    `sc`.`transportation_cost` AS `transportation_cost`,
    ROUND(COALESCE(`sc`.`material_cost`, 0) + COALESCE(`sc`.`transportation_cost`, 0), 2) AS `total_internal_shipping_cost`,
    ROUND((`sc`.`actual_shipping_charge` - COALESCE(`sc`.`material_cost`, 0)) - COALESCE(`sc`.`transportation_cost`, 0), 2) AS `estimated_shipping_margin`,
    `sc`.`charge_source` AS `charge_source`,
    `sc`.`charge_recorded_at` AS `charge_recorded_at`,
    1 AS `shipping_charge_count`
FROM `shipping_cost` `sc`
JOIN `package` `p`
    ON `p`.`package_id` = `sc`.`package_id`
JOIN `package_flow_type` `pft`
    ON `pft`.`package_flow_type_id` = `p`.`package_flow_type_id`
LEFT JOIN `customer` `c`
    ON `c`.`customer_id` = `p`.`recipient_customer_id`
LEFT JOIN `v_package_effective_status` `vpes`
    ON UNHEX(`vpes`.`package_id`) = `p`.`package_id`;

-- Converted binary columns: package_id
CREATE OR REPLACE VIEW `vw_package_facility_stays` AS
SELECT
    CAST(HEX(`x`.`package_id`) AS CHAR(32)) AS `package_id`,
    `x`.`entry_package_movement_id` AS `entry_package_movement_id`,
    `x`.`facility_id` AS `facility_id`,
    `x`.`facility_name` AS `facility_name`,
    `x`.`facility_type_code` AS `facility_type_code`,
    `x`.`facility_type_name` AS `facility_type_name`,
    `x`.`arrived_at` AS `arrived_at`,
    `x`.`departed_at` AS `departed_at`,
    TIMESTAMPDIFF(MINUTE, `x`.`arrived_at`, COALESCE(`x`.`departed_at`, NOW())) AS `dwell_minutes`,
    CASE
        WHEN `x`.`departed_at` IS NULL THEN 1
        ELSE 0
    END AS `is_current_facility`
FROM (
    SELECT
        `pm`.`package_id` AS `package_id`,
        `pm`.`package_movement_id` AS `entry_package_movement_id`,
        `pm`.`facility_id` AS `facility_id`,
        `f`.`facility_name` AS `facility_name`,
        `ft`.`facility_type_code` AS `facility_type_code`,
        `ft`.`facility_type_name` AS `facility_type_name`,
        `pm`.`event_timestamp` AS `arrived_at`,
        (
            SELECT MIN(`pm2`.`event_timestamp`)
            FROM `package_movement` `pm2`
            JOIN `package_movement_event_type` `met2`
                ON `pm2`.`package_movement_event_type_id` = `met2`.`package_movement_event_type_id`
            WHERE `pm2`.`package_id` = `pm`.`package_id`
              AND `met2`.`is_exit_event` = 1
              AND `pm2`.`event_timestamp` > `pm`.`event_timestamp`
              AND (
                    `pm2`.`facility_id` = `pm`.`facility_id`
                 OR `pm2`.`from_facility_id` = `pm`.`facility_id`
              )
        ) AS `departed_at`
    FROM `package_movement` `pm`
    JOIN `package_movement_event_type` `met`
        ON `pm`.`package_movement_event_type_id` = `met`.`package_movement_event_type_id`
    JOIN `facility` `f`
        ON `pm`.`facility_id` = `f`.`facility_id`
    JOIN `facility_type` `ft`
        ON `f`.`facility_type_id` = `ft`.`facility_type_id`
    WHERE `met`.`is_entry_event` = 1
) `x`;

-- Converted binary columns: customer_id_hex, customer_id
CREATE OR REPLACE VIEW `vw_customer_id_hex_lookup` AS
SELECT
    CAST(HEX(`customer`.`customer_id`) AS CHAR(32)) AS `customer_id_hex`,
    CAST(HEX(`customer`.`customer_id`) AS CHAR(32)) AS `customer_id`,
    `customer`.`first_name` AS `first_name`,
    `customer`.`last_name` AS `last_name`,
    `customer`.`email` AS `email`,
    `customer`.`city` AS `city`,
    `customer`.`state_code` AS `state_code`,
    `customer`.`zip_code` AS `zip_code`
FROM `customer`;

-- Converted binary columns: none; package_id remains internal inside COUNT(DISTINCT) only
CREATE OR REPLACE VIEW `vw_facility_processing_counts` AS
SELECT
    `pm`.`facility_id` AS `facility_id`,
    `f`.`facility_name` AS `facility_name`,
    `ft`.`facility_type_code` AS `facility_type_code`,
    `ft`.`facility_type_name` AS `facility_type_name`,
    COUNT(0) AS `movement_event_count`,
    SUM(CASE
        WHEN `met`.`is_processing_event` = 1 THEN 1
        ELSE 0
    END) AS `processing_event_count`,
    COUNT(DISTINCT `pm`.`package_id`) AS `packages_processed`,
    MAX(`pm`.`event_timestamp`) AS `most_recent_processed_at`
FROM `package_movement` `pm`
JOIN `package_movement_event_type` `met`
    ON `pm`.`package_movement_event_type_id` = `met`.`package_movement_event_type_id`
JOIN `facility` `f`
    ON `pm`.`facility_id` = `f`.`facility_id`
JOIN `facility_type` `ft`
    ON `f`.`facility_type_id` = `ft`.`facility_type_id`
GROUP BY
    `pm`.`facility_id`,
    `f`.`facility_name`,
    `ft`.`facility_type_code`,
    `ft`.`facility_type_name`;

-- Converted binary columns: package_id, package_customer_id, recipient_customer_id, sender_customer_id, sender_business_id, locker_customer_id
CREATE OR REPLACE VIEW `fact_smartlocker_assignment` AS
SELECT
    `la`.`locker_assignment_id` AS `locker_assignment_id`,
    CAST(HEX(`ptl`.`package_id`) AS CHAR(32)) AS `package_id`,
    `la`.`locker_id` AS `locker_id`,
    `sl`.`locker_location_id` AS `locker_location_id`,
    `ll`.`facility_id` AS `facility_id`,
    `f`.`territory_id` AS `facility_territory_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `package_customer_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `recipient_customer_id`,
    `p`.`package_flow_type_id` AS `package_flow_type_id`,
    `pft`.`package_flow_type_name` AS `package_flow_type_name`,
    CAST(HEX(`p`.`sender_customer_id`) AS CHAR(32)) AS `sender_customer_id`,
    CAST(HEX(`p`.`sender_business_id`) AS CHAR(32)) AS `sender_business_id`,
    CAST(HEX(`ptl`.`customer_id`) AS CHAR(32)) AS `locker_customer_id`,
    `la`.`assigned_at` AS `assigned_datetime`,
    `la`.`expires_at` AS `expiration_datetime`,
    `la`.`retrieved_at` AS `retrieved_datetime`,
    1 AS `locker_assignment_count`
FROM `lockerassignment` `la`
JOIN `package_to_locker` `ptl`
    ON `ptl`.`locker_assignment_id` = `la`.`locker_assignment_id`
JOIN `package` `p`
    ON `p`.`package_id` = `ptl`.`package_id`
JOIN `package_flow_type` `pft`
    ON `pft`.`package_flow_type_id` = `p`.`package_flow_type_id`
JOIN `smartlocker` `sl`
    ON `sl`.`locker_id` = `la`.`locker_id`
LEFT JOIN `lockerlocations` `ll`
    ON `ll`.`locker_location_id` = `sl`.`locker_location_id`
LEFT JOIN `facility` `f`
    ON `f`.`facility_id` = `ll`.`facility_id`;

-- Converted binary columns: delivery_fact_key, package_id, package_customer_id, recipient_customer_id, sender_customer_id, sender_business_id
CREATE OR REPLACE VIEW `fact_delivery` AS
SELECT
    CAST(HEX(`sd`.`package_id`) AS CHAR(32)) AS `delivery_fact_key`,
    CAST(HEX(`sd`.`package_id`) AS CHAR(32)) AS `package_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `package_customer_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `recipient_customer_id`,
    `p`.`package_flow_type_id` AS `package_flow_type_id`,
    `pft`.`package_flow_type_name` AS `package_flow_type_name`,
    CAST(HEX(`p`.`sender_customer_id`) AS CHAR(32)) AS `sender_customer_id`,
    CAST(HEX(`p`.`sender_business_id`) AS CHAR(32)) AS `sender_business_id`,
    `p`.`service_type_id` AS `service_type_id`,
    `vpes`.`operational_package_status_id` AS `package_status_id`,
    `vpes`.`operational_package_status_id` AS `operational_package_status_id`,
    `vpes`.`operational_package_status_name` AS `operational_status_name`,
    `vpes`.`effective_package_status_id` AS `effective_package_status_id`,
    `vpes`.`effective_package_status_name` AS `effective_status_name`,
    `vpes`.`has_open_incident` AS `has_open_incident`,
    `vpes`.`has_open_blocking_incident` AS `has_open_blocking_incident`,
    `vpes`.`open_incident_count` AS `open_incident_count`,
    `vpes`.`open_blocking_incident_count` AS `open_blocking_incident_count`,
    `p`.`received_date` AS `package_received_datetime`,
    `sd`.`created_at` AS `shippingdetails_created_datetime`,
    `sd`.`expected_delivery_date` AS `expected_delivery_date`,
    `sd`.`delivered_date` AS `delivered_date`,
    `sd`.`updated_at` AS `shippingdetails_updated_datetime`,
    `sd`.`recipient_first_name` AS `recipient_first_name`,
    `sd`.`recipient_middle_initial` AS `recipient_middle_initial`,
    `sd`.`recipient_last_name` AS `recipient_last_name`,
    `sd`.`recipient_address` AS `recipient_address`,
    `sd`.`sender_address` AS `sender_address`,
    `sd`.`estimated_delivery_distance` AS `distance_traveled`,
    1 AS `delivery_count`
FROM `shippingdetails` `sd`
JOIN `package` `p`
    ON `p`.`package_id` = `sd`.`package_id`
JOIN `package_flow_type` `pft`
    ON `pft`.`package_flow_type_id` = `p`.`package_flow_type_id`
LEFT JOIN `v_package_effective_status` `vpes`
    ON UNHEX(`vpes`.`package_id`) = `p`.`package_id`;

-- Converted binary columns: package_id, sender_customer_id, recipient_customer_id
CREATE OR REPLACE VIEW `vw_p2p_packages_ready_for_middle_mile` AS
WITH `latest_movement` AS (
    SELECT
        `pm`.`package_id` AS `package_id`,
        `pm`.`facility_id` AS `facility_id`,
        `pm`.`event_timestamp` AS `event_timestamp`,
        `pm`.`package_status_id` AS `package_status_id`,
        `met`.`event_type_name` AS `event_type_name`,
        ROW_NUMBER() OVER (
            PARTITION BY `pm`.`package_id`
            ORDER BY `pm`.`event_timestamp` DESC, `pm`.`package_movement_id` DESC
        ) AS `rn`
    FROM `package_movement` `pm`
    JOIN `package_movement_event_type` `met`
        ON `met`.`package_movement_event_type_id` = `pm`.`package_movement_event_type_id`
)
SELECT
    CAST(HEX(`p`.`package_id`) AS CHAR(32)) AS `package_id`,
    `st`.`service_type_name` AS `service_type`,
    CAST(HEX(`p`.`sender_customer_id`) AS CHAR(32)) AS `sender_customer_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `recipient_customer_id`,
    `sd`.`sender_territory_id` AS `sender_territory_id`,
    `sd`.`recipient_territory_id` AS `recipient_territory_id`,
    `lm`.`facility_id` AS `current_or_origin_facility_id`,
    `lm`.`event_timestamp` AS `latest_movement_timestamp`,
    `vpes`.`operational_package_status_id` AS `operational_package_status_id`,
    `vpes`.`operational_package_status_name` AS `operational_status_name`,
    `vpes`.`effective_package_status_id` AS `effective_package_status_id`,
    `vpes`.`effective_package_status_name` AS `effective_status_name`,
    `vpes`.`has_open_incident` AS `has_open_incident`,
    `vpes`.`has_open_blocking_incident` AS `has_open_blocking_incident`,
    `vpes`.`open_incident_count` AS `open_incident_count`,
    `vpes`.`open_blocking_incident_count` AS `open_blocking_incident_count`,
    `p`.`weight_oz` AS `weight_oz`,
    `p`.`length_in` AS `length_in`,
    `p`.`width_in` AS `width_in`,
    `p`.`height_in` AS `height_in`,
    `sd`.`estimated_delivery_distance` AS `estimated_delivery_distance`
FROM `package` `p`
JOIN `package_flow_type` `pft`
    ON `pft`.`package_flow_type_id` = `p`.`package_flow_type_id`
LEFT JOIN `service_type` `st`
    ON `st`.`service_type_id` = `p`.`service_type_id`
LEFT JOIN `shippingdetails` `sd`
    ON `sd`.`package_id` = `p`.`package_id`
LEFT JOIN `latest_movement` `lm`
    ON `lm`.`package_id` = `p`.`package_id`
   AND `lm`.`rn` = 1
LEFT JOIN `v_package_effective_status` `vpes`
    ON UNHEX(`vpes`.`package_id`) = `p`.`package_id`
WHERE `pft`.`package_flow_type_name` = 'P2P'
  AND (
        `lm`.`event_type_name` = 'Sent To Facility'
     OR `vpes`.`operational_package_status_name` = 'In Transit'
  );

-- Converted binary columns: none; package_id remains internal inside COUNT(DISTINCT) only
CREATE OR REPLACE VIEW `vw_facility_incident_delay_totals` AS
SELECT
    `i`.`facility_id` AS `facility_id`,
    `f`.`facility_name` AS `facility_name`,
    COUNT(0) AS `open_blocking_incident_count`,
    COUNT(DISTINCT `i`.`package_id`) AS `delayed_package_count`,
    MIN(`i`.`incident_date`) AS `oldest_open_blocking_incident_at`,
    MAX(`i`.`incident_date`) AS `latest_open_blocking_incident_at`
FROM `incident` `i`
JOIN `incident_status` `ist`
    ON `ist`.`incident_status_id` = `i`.`incident_status_id`
JOIN `incident_type` `it`
    ON `it`.`incident_type_id` = `i`.`incident_type_id`
LEFT JOIN `facility` `f`
    ON `f`.`facility_id` = `i`.`facility_id`
WHERE `ist`.`is_closed_status` = 0
  AND COALESCE(`it`.`blocks_package_movement`, 1) = 1
  AND `i`.`facility_id` IS NOT NULL
GROUP BY
    `i`.`facility_id`,
    `f`.`facility_name`;

-- Converted binary columns: package_id
CREATE OR REPLACE VIEW `fact_package_movement` AS
SELECT
    `pm`.`package_movement_id` AS `package_movement_id`,
    CAST(HEX(`pm`.`package_id`) AS CHAR(32)) AS `package_id`,
    `pm`.`package_movement_event_type_id` AS `package_movement_event_type_id`,
    `pm`.`package_status_id` AS `package_status_id`,
    `pm`.`facility_id` AS `facility_id`,
    `current_f`.`territory_id` AS `facility_territory_id`,
    `pm`.`from_facility_id` AS `from_facility_id`,
    `from_f`.`territory_id` AS `from_territory_id`,
    `pm`.`to_facility_id` AS `to_facility_id`,
    `to_f`.`territory_id` AS `to_territory_id`,
    `pm`.`processed_by_employee_id` AS `processed_by_employee_id`,
    `pm`.`processed_by_employee_id` AS `handled_by_employee_id`,
    `pm`.`event_timestamp` AS `event_datetime`,
    1 AS `movement_event_count`
FROM `package_movement` `pm`
LEFT JOIN `facility` `current_f`
    ON `current_f`.`facility_id` = `pm`.`facility_id`
LEFT JOIN `facility` `from_f`
    ON `from_f`.`facility_id` = `pm`.`from_facility_id`
LEFT JOIN `facility` `to_f`
    ON `to_f`.`facility_id` = `pm`.`to_facility_id`;

-- Converted binary columns: customer_id
CREATE OR REPLACE VIEW `vw_customer_accounts` AS
SELECT
    CAST(HEX(`c`.`customer_id`) AS CHAR(32)) AS `customer_id`,
    CONCAT(`c`.`first_name`, ' ', `c`.`last_name`) AS `customer_name`,
    `c`.`email` AS `customer_email`,
    `c`.`preferred_facility_id` AS `preferred_facility_id`,
    `f`.`facility_name` AS `preferred_facility_name`,
    `ul`.`user_id` AS `user_id`,
    `ul`.`username` AS `username`,
    `ul`.`email` AS `login_email`,
    `ul`.`is_active` AS `is_active`
FROM `customer` `c`
LEFT JOIN `user_logins` `ul`
    ON `c`.`user_id` = `ul`.`user_id`
LEFT JOIN `facility` `f`
    ON `c`.`preferred_facility_id` = `f`.`facility_id`;

-- Converted binary columns: package_id, customer_id
CREATE OR REPLACE VIEW `vw_incident_movement_summary` AS
SELECT
    `i`.`incident_id` AS `incident_id`,
    `i`.`incident_date` AS `incident_date`,
    `i`.`description` AS `description`,
    `it`.`type_name` AS `incident_type`,
    `it`.`type_category` AS `type_category`,
    `sev`.`severity_name` AS `severity_name`,
    `ist`.`status_name` AS `incident_status`,
    `i`.`reported_by_employee_id` AS `reported_by_employee_id`,
    `e`.`full_name` AS `reported_by_employee`,
    CAST(HEX(`i`.`package_id`) AS CHAR(32)) AS `package_id`,
    `i`.`package_movement_id` AS `package_movement_id`,
    `met`.`event_type_name` AS `movement_event_type`,
    CAST(HEX(`i`.`customer_id`) AS CHAR(32)) AS `customer_id`,
    CONCAT(`c`.`first_name`, ' ', `c`.`last_name`) AS `customer_name`,
    `i`.`facility_id` AS `facility_id`,
    `f`.`facility_name` AS `facility_name`,
    `ft`.`facility_type_code` AS `facility_type_code`,
    `ft`.`facility_type_name` AS `facility_type_name`
FROM `incident` `i`
JOIN `incident_type` `it`
    ON `i`.`incident_type_id` = `it`.`incident_type_id`
JOIN `incident_severity` `sev`
    ON `i`.`incident_severity_id` = `sev`.`incident_severity_id`
JOIN `incident_status` `ist`
    ON `i`.`incident_status_id` = `ist`.`incident_status_id`
JOIN `employee` `e`
    ON `i`.`reported_by_employee_id` = `e`.`employee_id`
LEFT JOIN `package_movement` `pm`
    ON `i`.`package_movement_id` = `pm`.`package_movement_id`
LEFT JOIN `package_movement_event_type` `met`
    ON `pm`.`package_movement_event_type_id` = `met`.`package_movement_event_type_id`
LEFT JOIN `customer` `c`
    ON `i`.`customer_id` = `c`.`customer_id`
LEFT JOIN `facility` `f`
    ON `i`.`facility_id` = `f`.`facility_id`
LEFT JOIN `facility_type` `ft`
    ON `f`.`facility_type_id` = `ft`.`facility_type_id`;

-- Converted binary columns: package_id, customer_id, recipient_customer_id, sender_customer_id, sender_business_id
CREATE OR REPLACE VIEW `fact_package` AS
SELECT
    CAST(HEX(`p`.`package_id`) AS CHAR(32)) AS `package_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `customer_id`,
    CAST(HEX(`p`.`recipient_customer_id`) AS CHAR(32)) AS `recipient_customer_id`,
    `p`.`package_flow_type_id` AS `package_flow_type_id`,
    `pft`.`package_flow_type_name` AS `package_flow_type_name`,
    CAST(HEX(`p`.`sender_customer_id`) AS CHAR(32)) AS `sender_customer_id`,
    CAST(HEX(`p`.`sender_business_id`) AS CHAR(32)) AS `sender_business_id`,
    `p`.`service_type_id` AS `service_type_id`,
    `vpes`.`operational_package_status_id` AS `package_status_id`,
    `vpes`.`operational_package_status_id` AS `operational_package_status_id`,
    `vpes`.`operational_package_status_name` AS `operational_status_name`,
    `vpes`.`effective_package_status_id` AS `effective_package_status_id`,
    `vpes`.`effective_package_status_name` AS `effective_status_name`,
    `vpes`.`has_open_incident` AS `has_open_incident`,
    `vpes`.`has_open_blocking_incident` AS `has_open_blocking_incident`,
    `vpes`.`open_incident_count` AS `open_incident_count`,
    `vpes`.`open_blocking_incident_count` AS `open_blocking_incident_count`,
    `p`.`received_date` AS `received_datetime`,
    `p`.`weight_oz` AS `weight_oz`,
    `p`.`length_in` AS `length_in`,
    `p`.`width_in` AS `width_in`,
    `p`.`height_in` AS `height_in`,
    CASE
        WHEN `p`.`length_in` IS NOT NULL
         AND `p`.`width_in` IS NOT NULL
         AND `p`.`height_in` IS NOT NULL
            THEN (`p`.`length_in` * `p`.`width_in`) * `p`.`height_in`
        ELSE NULL
    END AS `package_volume_cubic_in`,
    1 AS `package_count`
FROM `package` `p`
JOIN `package_flow_type` `pft`
    ON `pft`.`package_flow_type_id` = `p`.`package_flow_type_id`
LEFT JOIN `v_package_effective_status` `vpes`
    ON UNHEX(`vpes`.`package_id`) = `p`.`package_id`;

-- Converted binary columns: package_id
CREATE OR REPLACE VIEW `vw_facility_lane_counts` AS
SELECT
    `pm`.`from_facility_id` AS `from_facility_id`,
    `from_f`.`facility_name` AS `from_facility_name`,
    `pm`.`to_facility_id` AS `to_facility_id`,
    `to_f`.`facility_name` AS `to_facility_name`,
    COUNT(0) AS `movement_event_count`,
    COUNT(DISTINCT `pm`.`package_id`) AS `package_count`,
    MIN(`pm`.`event_timestamp`) AS `first_moved_at`,
    MAX(`pm`.`event_timestamp`) AS `last_moved_at`
FROM `package_movement` `pm`
JOIN `facility` `from_f`
    ON `pm`.`from_facility_id` = `from_f`.`facility_id`
JOIN `facility` `to_f`
    ON `pm`.`to_facility_id` = `to_f`.`facility_id`
GROUP BY
    `pm`.`from_facility_id`,
    `from_f`.`facility_name`,
    `pm`.`to_facility_id`,
    `to_f`.`facility_name`;

-- Converted binary columns: package_id, customer_id
CREATE OR REPLACE VIEW `vw_incident_summary` AS
SELECT
    `i`.`incident_id` AS `incident_id`,
    `i`.`incident_date` AS `incident_date`,
    `i`.`description` AS `description`,
    `it`.`type_name` AS `incident_type`,
    `it`.`type_category` AS `type_category`,
    `sev`.`severity_name` AS `severity_name`,
    `sev`.`sort_order` AS `severity_order`,
    `ist`.`status_name` AS `incident_status`,
    `ist`.`is_closed_status` AS `is_closed_status`,
    `i`.`reported_by_employee_id` AS `reported_by_employee_id`,
    `e`.`full_name` AS `reported_by_employee`,
    CAST(HEX(`i`.`package_id`) AS CHAR(32)) AS `package_id`,
    CAST(HEX(`i`.`customer_id`) AS CHAR(32)) AS `customer_id`,
    CONCAT(`c`.`first_name`, ' ', `c`.`last_name`) AS `customer_name`,
    `i`.`facility_id` AS `facility_id`,
    `f`.`facility_name` AS `facility_name`
FROM `incident` `i`
JOIN `incident_type` `it`
    ON `i`.`incident_type_id` = `it`.`incident_type_id`
JOIN `incident_severity` `sev`
    ON `i`.`incident_severity_id` = `sev`.`incident_severity_id`
JOIN `incident_status` `ist`
    ON `i`.`incident_status_id` = `ist`.`incident_status_id`
JOIN `employee` `e`
    ON `i`.`reported_by_employee_id` = `e`.`employee_id`
LEFT JOIN `customer` `c`
    ON `i`.`customer_id` = `c`.`customer_id`
LEFT JOIN `facility` `f`
    ON `i`.`facility_id` = `f`.`facility_id`;

-- Converted binary columns: package_id
CREATE OR REPLACE VIEW `vw_package_route_history` AS
SELECT
    `pm`.`package_movement_id` AS `package_movement_id`,
    CAST(HEX(`pm`.`package_id`) AS CHAR(32)) AS `package_id`,
    `pm`.`event_timestamp` AS `event_timestamp`,
    `met`.`event_type_name` AS `event_type_name`,
    `ps`.`status_name` AS `package_status`,
    `pm`.`package_status_id` AS `movement_package_status_id`,
    `vpes`.`operational_package_status_id` AS `operational_package_status_id`,
    `vpes`.`operational_package_status_name` AS `operational_status_name`,
    `vpes`.`effective_package_status_id` AS `effective_package_status_id`,
    `vpes`.`effective_package_status_name` AS `effective_status_name`,
    `vpes`.`has_open_incident` AS `has_open_incident`,
    `vpes`.`has_open_blocking_incident` AS `has_open_blocking_incident`,
    `vpes`.`open_incident_count` AS `open_incident_count`,
    `vpes`.`open_blocking_incident_count` AS `open_blocking_incident_count`,
    `pm`.`facility_id` AS `facility_id`,
    `f`.`facility_name` AS `facility_name`,
    `ft`.`facility_type_code` AS `facility_type_code`,
    `ft`.`facility_type_name` AS `facility_type_name`,
    `pm`.`from_facility_id` AS `from_facility_id`,
    `from_f`.`facility_name` AS `from_facility_name`,
    `pm`.`to_facility_id` AS `to_facility_id`,
    `to_f`.`facility_name` AS `to_facility_name`,
    `pm`.`processed_by_employee_id` AS `processed_by_employee_id`,
    `e`.`full_name` AS `processed_by_employee`,
    `pm`.`movement_note` AS `movement_note`
FROM `package_movement` `pm`
JOIN `package_movement_event_type` `met`
    ON `pm`.`package_movement_event_type_id` = `met`.`package_movement_event_type_id`
JOIN `package_status` `ps`
    ON `pm`.`package_status_id` = `ps`.`package_status_id`
LEFT JOIN `facility` `f`
    ON `pm`.`facility_id` = `f`.`facility_id`
LEFT JOIN `facility_type` `ft`
    ON `f`.`facility_type_id` = `ft`.`facility_type_id`
LEFT JOIN `facility` `from_f`
    ON `pm`.`from_facility_id` = `from_f`.`facility_id`
LEFT JOIN `facility` `to_f`
    ON `pm`.`to_facility_id` = `to_f`.`facility_id`
LEFT JOIN `employee` `e`
    ON `pm`.`processed_by_employee_id` = `e`.`employee_id`
LEFT JOIN `v_package_effective_status` `vpes`
    ON UNHEX(`vpes`.`package_id`) = `pm`.`package_id`;

-- Converted binary columns: package_id, customer_id
CREATE OR REPLACE VIEW `fact_refund` AS
SELECT
    `r`.`refund_id` AS `refund_id`,
    CAST(HEX(`r`.`package_id`) AS CHAR(32)) AS `package_id`,
    CAST(HEX(`r`.`customer_id`) AS CHAR(32)) AS `customer_id`,
    `c`.`territory_id` AS `customer_territory_id`,
    `i`.`incident_id` AS `incident_id`,
    `i`.`facility_id` AS `refund_facility_id`,
    `f`.`territory_id` AS `refund_facility_territory_id`,
    `i`.`reported_by_employee_id` AS `reported_by_employee_id`,
    `ef`.`territory_id` AS `employee_territory_id`,
    `i`.`incident_type_id` AS `incident_type_id`,
    `i`.`incident_severity_id` AS `incident_severity_id`,
    `i`.`incident_status_id` AS `incident_status_id`,
    `p`.`service_type_id` AS `service_type_id`,
    `r`.`refund_date` AS `refund_datetime`,
    `r`.`refund_amount` AS `refund_amount`,
    `r`.`refund_status` AS `refund_status`,
    `r`.`refund_reason` AS `refund_reason`,
    `r`.`reviewed_by_employee_id` AS `reviewed_by_employee_id`,
    `r`.`reviewed_at` AS `reviewed_at`,
    `r`.`paid_at` AS `paid_at`,
    1 AS `refund_count`
FROM `refunds` `r`
JOIN `package` `p`
    ON `p`.`package_id` = `r`.`package_id`
LEFT JOIN `customer` `c`
    ON `c`.`customer_id` = `r`.`customer_id`
LEFT JOIN `incident` `i`
    ON `i`.`incident_id` = `r`.`incident_id`
LEFT JOIN `facility` `f`
    ON `f`.`facility_id` = `i`.`facility_id`
LEFT JOIN `employee` `e`
    ON `e`.`employee_id` = `i`.`reported_by_employee_id`
LEFT JOIN `departments` `d`
    ON `d`.`department_id` = `e`.`department_id`
LEFT JOIN `facility` `ef`
    ON `ef`.`facility_id` = `d`.`facility_id`;

-- Converted binary columns: customer_id
CREATE OR REPLACE VIEW `dim_customer` AS
SELECT
    CAST(HEX(`c`.`customer_id`) AS CHAR(32)) AS `customer_id`,
    `c`.`territory_id` AS `territory_id`,
    `c`.`first_name` AS `first_name`,
    `c`.`middle_initial` AS `middle_initial`,
    `c`.`last_name` AS `last_name`,
    TRIM(CONCAT(`c`.`first_name`, ' ', COALESCE(CONCAT(`c`.`middle_initial`, '. '), ''), `c`.`last_name`)) AS `customer_name`,
    `c`.`city` AS `city`,
    `c`.`state_code` AS `state_code`,
    `c`.`zip_code` AS `zip_code`,
    `c`.`preferred_facility_id` AS `preferred_facility_id`,
    `pf`.`territory_id` AS `preferred_facility_territory_id`,
    `c`.`birth_date` AS `birth_date`,
    TIMESTAMPDIFF(YEAR, `c`.`birth_date`, CURDATE()) AS `age_years`,
    `c`.`marital_status` AS `marital_status`,
    `c`.`gender` AS `gender`,
    `c`.`email_address` AS `email_address`,
    `c`.`annual_income` AS `annual_income`,
    `c`.`total_children` AS `total_children`,
    `c`.`education_level` AS `education_level`,
    `c`.`occupation` AS `occupation`,
    `c`.`home_owner` AS `home_owner`,
    CAST(`c`.`created_at` AS DATE) AS `customer_created_date`
FROM `customer` `c`
LEFT JOIN `facility` `pf`
    ON `pf`.`facility_id` = `c`.`preferred_facility_id`;

-- Validation: list all current view columns and types.
SELECT
    `TABLE_NAME`,
    `COLUMN_NAME`,
    `DATA_TYPE`,
    `CHARACTER_MAXIMUM_LENGTH`,
    `NUMERIC_PRECISION`,
    `NUMERIC_SCALE`
FROM `INFORMATION_SCHEMA`.`COLUMNS`
WHERE `TABLE_SCHEMA` = DATABASE()
  AND `TABLE_NAME` IN (
      SELECT `TABLE_NAME`
      FROM `INFORMATION_SCHEMA`.`VIEWS`
      WHERE `TABLE_SCHEMA` = DATABASE()
  )
ORDER BY `TABLE_NAME`, `ORDINAL_POSITION`;

-- Validation: any remaining binary/blob columns in views should return zero rows.
SELECT
    `TABLE_NAME`,
    `COLUMN_NAME`,
    `DATA_TYPE`,
    `CHARACTER_MAXIMUM_LENGTH`
FROM `INFORMATION_SCHEMA`.`COLUMNS`
WHERE `TABLE_SCHEMA` = DATABASE()
  AND `TABLE_NAME` IN (
      SELECT `TABLE_NAME`
      FROM `INFORMATION_SCHEMA`.`VIEWS`
      WHERE `TABLE_SCHEMA` = DATABASE()
  )
  AND `DATA_TYPE` IN ('binary', 'varbinary', 'blob', 'tinyblob', 'mediumblob', 'longblob')
ORDER BY `TABLE_NAME`, `COLUMN_NAME`;

-- Validation: spot-check HEX readability and lengths in key reporting views.
SELECT
    `package_id`,
    `customer_id`,
    `recipient_customer_id`,
    `sender_customer_id`,
    `sender_business_id`,
    CHAR_LENGTH(`package_id`) AS `package_id_len`,
    (`sender_customer_id` IS NULL OR REGEXP_LIKE(`sender_customer_id`, '^[0-9A-F]{32}$')) AS `sender_customer_hex_ok`,
    (`sender_business_id` IS NULL OR REGEXP_LIKE(`sender_business_id`, '^[0-9A-F]{32}$')) AS `sender_business_hex_ok`
FROM `fact_package`
LIMIT 5;

SELECT
    `package_movement_id`,
    `package_id`,
    CHAR_LENGTH(`package_id`) AS `package_id_len`,
    REGEXP_LIKE(`package_id`, '^[0-9A-F]{32}$') AS `package_id_hex_ok`
FROM `fact_package_movement`
LIMIT 5;

SELECT
    `refund_id`,
    `package_id`,
    `customer_id`,
    CHAR_LENGTH(`package_id`) AS `package_id_len`,
    REGEXP_LIKE(`package_id`, '^[0-9A-F]{32}$') AS `package_id_hex_ok`,
    REGEXP_LIKE(`customer_id`, '^[0-9A-F]{32}$') AS `customer_id_hex_ok`
FROM `fact_refund`
LIMIT 5;

SELECT
    `incident_id`,
    `package_id`,
    `customer_id`,
    (`package_id` IS NULL OR REGEXP_LIKE(`package_id`, '^[0-9A-F]{32}$')) AS `package_id_hex_ok`,
    (`customer_id` IS NULL OR REGEXP_LIKE(`customer_id`, '^[0-9A-F]{32}$')) AS `customer_id_hex_ok`
FROM `fact_incident`
LIMIT 5;

SELECT
    `package_movement_id`,
    `package_id`,
    `from_facility_id`,
    `to_facility_id`,
    `processed_by_employee_id`,
    REGEXP_LIKE(`package_id`, '^[0-9A-F]{32}$') AS `package_id_hex_ok`
FROM `vw_package_route_history`
LIMIT 5;

SELECT
    `locker_assignment_id`,
    `package_id`,
    `package_customer_id`,
    `recipient_customer_id`,
    `sender_customer_id`,
    `sender_business_id`,
    `locker_customer_id`
FROM `fact_smartlocker_assignment`
LIMIT 5;

-- Validation: nullability checks for optional foreign keys that were converted to HEX.
SELECT
    SUM(`sender_customer_id` IS NULL) AS `null_sender_customer_id_rows`,
    SUM(`sender_business_id` IS NULL) AS `null_sender_business_id_rows`
FROM `fact_package`;

-- Validation: row count sanity checks for key reporting views.
SELECT 'package_vs_fact_package' AS `check_name`, (SELECT COUNT(*) FROM `package`) AS `base_count`, (SELECT COUNT(*) FROM `fact_package`) AS `view_count`
UNION ALL
SELECT 'shippingdetails_vs_fact_delivery', (SELECT COUNT(*) FROM `shippingdetails`), (SELECT COUNT(*) FROM `fact_delivery`)
UNION ALL
SELECT 'refunds_vs_fact_refund', (SELECT COUNT(*) FROM `refunds`), (SELECT COUNT(*) FROM `fact_refund`)
UNION ALL
SELECT 'shipping_cost_vs_fact_shipping_revenue', (SELECT COUNT(*) FROM `shipping_cost`), (SELECT COUNT(*) FROM `fact_shipping_revenue`);
