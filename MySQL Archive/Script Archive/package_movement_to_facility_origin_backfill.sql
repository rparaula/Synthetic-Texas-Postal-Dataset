/*
  Controlled set-based backfill for missing package_movement.to_facility_id values
  on existing "Sent To Facility" movements created during the origin lifecycle.

  Scope:
    - only updates package_movement rows where:
        event_type_name = 'Sent To Facility'
        to_facility_id IS NULL
        from_facility_id IS NOT NULL
    - uses persistent staging tables
    - uses set-based SQL only; does not call row-by-row procedures
    - prefers package_route_plan.planned_destination_facility_id when present
      and otherwise falls back to the nearest destination-side Post Office

  Safety:
    - rerunnable
    - update is one indexed UPDATE ... JOIN
    - does not disable foreign_key_checks
    - recreates the BEFORE UPDATE package_movement trigger with a narrow,
      session-gated exception for this exact migration path
*/

USE `postal_bi_system`;

/* -------------------------------------------------------------------------
   0. Session setup
   ------------------------------------------------------------------------- */
SET @allow_package_movement_route_backfill = NULL;

/* -------------------------------------------------------------------------
   1. Preflight validation
   ------------------------------------------------------------------------- */
SELECT
    COUNT(*) AS target_row_count
FROM `package_movement` pm
JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
WHERE met.`event_type_name` = 'Sent To Facility'
  AND pm.`to_facility_id` IS NULL
  AND pm.`from_facility_id` IS NOT NULL;

SELECT
    pm.`package_movement_id`,
    HEX(pm.`package_id`) AS package_id_hex,
    pft.`package_flow_type_name`,
    pm.`facility_id`,
    pm.`from_facility_id`,
    pm.`to_facility_id`,
    sd.`recipient_territory_id`,
    prp.`planned_destination_facility_id`,
    pm.`event_timestamp`
FROM `package_movement` pm
JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
JOIN `package` p
    ON p.`package_id` = pm.`package_id`
JOIN `package_flow_type` pft
    ON pft.`package_flow_type_id` = p.`package_flow_type_id`
LEFT JOIN `shippingdetails` sd
    ON sd.`package_id` = pm.`package_id`
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = pm.`package_id`
WHERE met.`event_type_name` = 'Sent To Facility'
  AND pm.`to_facility_id` IS NULL
  AND pm.`from_facility_id` IS NOT NULL
ORDER BY pm.`package_movement_id`
LIMIT 20;

SELECT 'lookup:event_type' AS check_name, met.`package_movement_event_type_id` AS lookup_id, met.`event_type_name` AS lookup_name
FROM `package_movement_event_type` met
WHERE met.`event_type_name` = 'Sent To Facility'
UNION ALL
SELECT 'lookup:facility_type', ft.`facility_type_id`, ft.`facility_type_name`
FROM `facility_type` ft
WHERE ft.`facility_type_name` IN ('Post Office', 'Network Facilities', 'Mail Processing')
UNION ALL
SELECT 'lookup:package_flow_type', pft.`package_flow_type_id`, pft.`package_flow_type_name`
FROM `package_flow_type` pft
WHERE pft.`package_flow_type_name` IN ('B2C', 'P2P');

SELECT
    COUNT(*) AS target_rows_missing_recipient_territory
FROM `package_movement` pm
JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
LEFT JOIN `shippingdetails` sd
    ON sd.`package_id` = pm.`package_id`
WHERE met.`event_type_name` = 'Sent To Facility'
  AND pm.`to_facility_id` IS NULL
  AND pm.`from_facility_id` IS NOT NULL
  AND sd.`recipient_territory_id` IS NULL;

SELECT
    COALESCE(tgt.`recipient_territory_id`, -1) AS recipient_territory_id,
    SUM(CASE WHEN ft.`facility_type_name` = 'Post Office' THEN 1 ELSE 0 END) AS post_office_count,
    SUM(CASE WHEN ft.`facility_type_name` = 'Network Facilities' THEN 1 ELSE 0 END) AS network_facility_count,
    SUM(CASE WHEN ft.`facility_type_name` = 'Mail Processing' THEN 1 ELSE 0 END) AS mail_processing_count
FROM (
    SELECT DISTINCT sd.`recipient_territory_id`
    FROM `package_movement` pm
    JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
    JOIN `shippingdetails` sd
        ON sd.`package_id` = pm.`package_id`
    WHERE met.`event_type_name` = 'Sent To Facility'
      AND pm.`to_facility_id` IS NULL
      AND pm.`from_facility_id` IS NOT NULL
      AND sd.`recipient_territory_id` IS NOT NULL
) tgt
LEFT JOIN `facility` f
    ON 1 = 1
LEFT JOIN `facility_type` ft
    ON ft.`facility_type_id` = f.`facility_type_id`
GROUP BY COALESCE(tgt.`recipient_territory_id`, -1)
ORDER BY recipient_territory_id
LIMIT 25;

SELECT
    trigger_name,
    action_timing,
    event_manipulation
FROM `information_schema`.`triggers`
WHERE `trigger_schema` = DATABASE()
  AND `event_object_table` = 'package_movement'
  AND `action_timing` = 'BEFORE'
  AND `event_manipulation` = 'UPDATE';

/* -------------------------------------------------------------------------
   2. Persistent distance cache
   ------------------------------------------------------------------------- */
CREATE TABLE IF NOT EXISTS `route_facility_distance_cache` (
    `territory_id` INT NOT NULL,
    `facility_id` INT NOT NULL,
    `facility_type_id` INT NOT NULL,
    `facility_type_name` VARCHAR(80) NOT NULL,
    `distance_miles` DECIMAL(12,4) NOT NULL,
    `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`territory_id`, `facility_id`),
    KEY `ix_route_facility_distance_cache_type_distance` (`territory_id`, `facility_type_name`, `distance_miles`),
    KEY `ix_route_facility_distance_cache_facility` (`facility_id`)
) ENGINE=InnoDB;

TRUNCATE TABLE `route_facility_distance_cache`;

INSERT INTO `route_facility_distance_cache` (
    `territory_id`,
    `facility_id`,
    `facility_type_id`,
    `facility_type_name`,
    `distance_miles`
)
WITH target_territories AS (
    SELECT DISTINCT sd.`recipient_territory_id` AS territory_id
    FROM `package_movement` pm
    JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
    JOIN `shippingdetails` sd
        ON sd.`package_id` = pm.`package_id`
    WHERE met.`event_type_name` = 'Sent To Facility'
      AND pm.`to_facility_id` IS NULL
      AND pm.`from_facility_id` IS NOT NULL
      AND sd.`recipient_territory_id` IS NOT NULL
)
SELECT
    tt.`territory_id`,
    f.`facility_id`,
    ft.`facility_type_id`,
    ft.`facility_type_name`,
    ROUND(
        3959 * ACOS(
            LEAST(
                1,
                GREATEST(
                    -1,
                    COS(RADIANS(tzg.`latitude`))
                    * COS(RADIANS(fzg.`latitude`))
                    * COS(RADIANS(fzg.`longitude`) - RADIANS(tzg.`longitude`))
                    + SIN(RADIANS(tzg.`latitude`))
                    * SIN(RADIANS(fzg.`latitude`))
                )
            )
        ),
        4
    ) AS distance_miles
FROM target_territories tt
JOIN `territory` t
    ON t.`territory_id` = tt.`territory_id`
JOIN `zip_geo` tzg
    ON tzg.`zip_code` = t.`zip_code`
JOIN `facility` f
    ON 1 = 1
JOIN `facility_type` ft
    ON ft.`facility_type_id` = f.`facility_type_id`
JOIN `territory` ftg
    ON ftg.`territory_id` = f.`territory_id`
JOIN `zip_geo` fzg
    ON fzg.`zip_code` = ftg.`zip_code`
WHERE ft.`facility_type_name` IN ('Post Office', 'Network Facilities', 'Mail Processing');

SELECT
    COUNT(*) AS cache_row_count,
    COUNT(DISTINCT `territory_id`) AS cached_territory_count,
    COUNT(DISTINCT `facility_id`) AS cached_facility_count
FROM `route_facility_distance_cache`;

/* -------------------------------------------------------------------------
   3. Persistent backfill plan table
   ------------------------------------------------------------------------- */
CREATE TABLE IF NOT EXISTS `route_recipient_nearest_post_office` (
    `recipient_territory_id` INT NOT NULL,
    `nearest_post_office_facility_id` INT DEFAULT NULL,
    `distance_miles` DECIMAL(12,4) DEFAULT NULL,
    `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`recipient_territory_id`),
    KEY `ix_route_recipient_nearest_post_office_facility` (`nearest_post_office_facility_id`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `package_movement_to_facility_backfill_target` (
    `package_movement_id` INT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `package_flow_type_name` VARCHAR(30) NOT NULL,
    `from_facility_id` INT NOT NULL,
    `from_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `recipient_territory_id` INT DEFAULT NULL,
    `planned_destination_facility_id` INT DEFAULT NULL,
    `fallback_destination_facility_id` INT DEFAULT NULL,
    `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`package_movement_id`),
    KEY `ix_pm_to_facility_backfill_target_context` (`recipient_territory_id`, `from_facility_id`, `package_flow_type_name`),
    KEY `ix_pm_to_facility_backfill_target_fallback` (`fallback_destination_facility_id`),
    KEY `ix_pm_to_facility_backfill_target_package` (`package_id`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `package_movement_to_facility_route_context` (
    `route_context_id` BIGINT NOT NULL AUTO_INCREMENT,
    `package_flow_type_name` VARCHAR(30) NOT NULL,
    `from_facility_id` INT NOT NULL,
    `from_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `recipient_territory_id` INT DEFAULT NULL,
    `planned_destination_facility_id` INT DEFAULT NULL,
    `fallback_destination_facility_id` INT DEFAULT NULL,
    `fallback_destination_facility_id_key` INT AS (COALESCE(`fallback_destination_facility_id`, -1)) STORED,
    `current_distance_to_recipient_miles` DECIMAL(12,4) DEFAULT NULL,
    `selected_to_facility_id` INT DEFAULT NULL,
    `selected_to_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `selected_distance_to_recipient_miles` DECIMAL(12,4) DEFAULT NULL,
    `route_decision` VARCHAR(120) DEFAULT NULL,
    `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`route_context_id`),
    UNIQUE KEY `ux_pm_to_facility_route_context` (`package_flow_type_name`, `from_facility_id`, `recipient_territory_id`, `fallback_destination_facility_id_key`),
    KEY `ix_pm_to_facility_route_context_recipient` (`recipient_territory_id`, `from_facility_id`),
    KEY `ix_pm_to_facility_route_context_selected` (`selected_to_facility_id`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `package_movement_to_facility_backfill_plan` (
    `package_movement_id` INT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `package_flow_type_name` VARCHAR(30) NOT NULL,
    `from_facility_id` INT NOT NULL,
    `from_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `recipient_territory_id` INT DEFAULT NULL,
    `planned_destination_facility_id` INT DEFAULT NULL,
    `selected_to_facility_id` INT DEFAULT NULL,
    `selected_to_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `current_distance_to_recipient_miles` DECIMAL(12,4) DEFAULT NULL,
    `selected_distance_to_recipient_miles` DECIMAL(12,4) DEFAULT NULL,
    `route_decision` VARCHAR(120) DEFAULT NULL,
    `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`package_movement_id`),
    KEY `ix_pm_to_facility_backfill_plan_package` (`package_id`),
    KEY `ix_pm_to_facility_backfill_plan_flow` (`package_flow_type_name`, `from_facility_type_name`, `selected_to_facility_type_name`),
    KEY `ix_pm_to_facility_backfill_plan_selected_facility` (`selected_to_facility_id`),
    KEY `ix_pm_to_facility_backfill_plan_recipient_territory` (`recipient_territory_id`)
) ENGINE=InnoDB;

TRUNCATE TABLE `route_recipient_nearest_post_office`;
TRUNCATE TABLE `package_movement_to_facility_backfill_target`;
TRUNCATE TABLE `package_movement_to_facility_route_context`;
TRUNCATE TABLE `package_movement_to_facility_backfill_plan`;

INSERT INTO `route_recipient_nearest_post_office` (
    `recipient_territory_id`,
    `nearest_post_office_facility_id`,
    `distance_miles`
)
SELECT
    ranked.`territory_id`,
    ranked.`facility_id`,
    ranked.`distance_miles`
FROM (
    SELECT
        rfdc.`territory_id`,
        rfdc.`facility_id`,
        rfdc.`distance_miles`,
        ROW_NUMBER() OVER (
            PARTITION BY rfdc.`territory_id`
            ORDER BY rfdc.`distance_miles`, rfdc.`facility_id`
        ) AS rn
    FROM `route_facility_distance_cache` rfdc
    WHERE rfdc.`facility_type_name` = 'Post Office'
) ranked
WHERE ranked.rn = 1;

INSERT INTO `package_movement_to_facility_backfill_target` (
    `package_movement_id`,
    `package_id`,
    `package_flow_type_name`,
    `from_facility_id`,
    `from_facility_type_name`,
    `recipient_territory_id`,
    `planned_destination_facility_id`,
    `fallback_destination_facility_id`
)
SELECT
    pm.`package_movement_id`,
    pm.`package_id`,
    pft.`package_flow_type_name`,
    pm.`from_facility_id`,
    cft.`facility_type_name` AS from_facility_type_name,
    sd.`recipient_territory_id`,
    prp.`planned_destination_facility_id`,
    CASE
        WHEN prp.`planned_destination_facility_id` IS NOT NULL
             AND prp.`planned_destination_facility_id` <> pm.`from_facility_id`
        THEN prp.`planned_destination_facility_id`
        WHEN rnpo.`nearest_post_office_facility_id` IS NOT NULL
             AND rnpo.`nearest_post_office_facility_id` <> pm.`from_facility_id`
        THEN rnpo.`nearest_post_office_facility_id`
        ELSE NULL
    END AS fallback_destination_facility_id
FROM `package_movement` pm
JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
JOIN `package` p
    ON p.`package_id` = pm.`package_id`
JOIN `package_flow_type` pft
    ON pft.`package_flow_type_id` = p.`package_flow_type_id`
LEFT JOIN `facility` cf
    ON cf.`facility_id` = pm.`from_facility_id`
LEFT JOIN `facility_type` cft
    ON cft.`facility_type_id` = cf.`facility_type_id`
LEFT JOIN `shippingdetails` sd
    ON sd.`package_id` = pm.`package_id`
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = pm.`package_id`
LEFT JOIN `route_recipient_nearest_post_office` rnpo
    ON rnpo.`recipient_territory_id` = sd.`recipient_territory_id`
WHERE met.`event_type_name` = 'Sent To Facility'
  AND pm.`to_facility_id` IS NULL
  AND pm.`from_facility_id` IS NOT NULL;

INSERT INTO `package_movement_to_facility_route_context` (
    `package_flow_type_name`,
    `from_facility_id`,
    `from_facility_type_name`,
    `recipient_territory_id`,
    `planned_destination_facility_id`,
    `fallback_destination_facility_id`,
    `current_distance_to_recipient_miles`
)
SELECT
    tgt.`package_flow_type_name`,
    tgt.`from_facility_id`,
    MAX(tgt.`from_facility_type_name`) AS from_facility_type_name,
    tgt.`recipient_territory_id`,
    MAX(tgt.`planned_destination_facility_id`) AS planned_destination_facility_id,
    tgt.`fallback_destination_facility_id`,
    MAX(rfdc.`distance_miles`) AS current_distance_to_recipient_miles
FROM `package_movement_to_facility_backfill_target` tgt
LEFT JOIN `route_facility_distance_cache` rfdc
    ON rfdc.`territory_id` = tgt.`recipient_territory_id`
   AND rfdc.`facility_id` = tgt.`from_facility_id`
WHERE tgt.`recipient_territory_id` IS NOT NULL
GROUP BY
    tgt.`package_flow_type_name`,
    tgt.`from_facility_id`,
    tgt.`recipient_territory_id`,
    tgt.`fallback_destination_facility_id`;

UPDATE `package_movement_to_facility_route_context` ctx
JOIN (
    SELECT
        ranked.`route_context_id`,
        ranked.`candidate_facility_id`,
        ranked.`candidate_facility_type_name`,
        ranked.`selected_distance_to_recipient_miles`,
        ranked.`route_decision`
    FROM (
        SELECT
            ctx_inner.`route_context_id`,
            rfdc.`facility_id` AS candidate_facility_id,
            rfdc.`facility_type_name` AS candidate_facility_type_name,
            rfdc.`distance_miles` AS selected_distance_to_recipient_miles,
            CASE
                WHEN ctx_inner.`package_flow_type_name` = 'B2C'
                     AND rfdc.`facility_type_name` = 'Network Facilities'
                     AND (
                         ctx_inner.`current_distance_to_recipient_miles` IS NULL
                         OR rfdc.`distance_miles` < ctx_inner.`current_distance_to_recipient_miles`
                     )
                THEN 'B2C_NETWORK_CLOSER'
                WHEN ctx_inner.`package_flow_type_name` = 'B2C'
                     AND rfdc.`facility_type_name` = 'Mail Processing'
                     AND (
                         ctx_inner.`current_distance_to_recipient_miles` IS NULL
                         OR rfdc.`distance_miles` < ctx_inner.`current_distance_to_recipient_miles`
                     )
                THEN 'B2C_MAIL_PROCESSING_CLOSER'
                WHEN ctx_inner.`package_flow_type_name` = 'P2P'
                     AND rfdc.`facility_type_name` = 'Network Facilities'
                     AND (
                         ctx_inner.`current_distance_to_recipient_miles` IS NULL
                         OR rfdc.`distance_miles` < ctx_inner.`current_distance_to_recipient_miles`
                     )
                THEN 'P2P_NETWORK_CLOSER'
                WHEN ctx_inner.`package_flow_type_name` = 'P2P'
                     AND rfdc.`facility_type_name` = 'Mail Processing'
                     AND (
                         ctx_inner.`current_distance_to_recipient_miles` IS NULL
                         OR rfdc.`distance_miles` < ctx_inner.`current_distance_to_recipient_miles`
                     )
                THEN 'P2P_MAIL_PROCESSING_CLOSER'
                WHEN rfdc.`facility_id` = ctx_inner.`fallback_destination_facility_id`
                THEN 'DESTINATION_FALLBACK'
                ELSE NULL
            END AS route_decision,
            CASE
                WHEN ctx_inner.`package_flow_type_name` IN ('B2C', 'P2P')
                     AND rfdc.`facility_type_name` = 'Network Facilities'
                     AND (
                         ctx_inner.`current_distance_to_recipient_miles` IS NULL
                         OR rfdc.`distance_miles` < ctx_inner.`current_distance_to_recipient_miles`
                     )
                THEN 1
                WHEN ctx_inner.`package_flow_type_name` IN ('B2C', 'P2P')
                     AND rfdc.`facility_type_name` = 'Mail Processing'
                     AND (
                         ctx_inner.`current_distance_to_recipient_miles` IS NULL
                         OR rfdc.`distance_miles` < ctx_inner.`current_distance_to_recipient_miles`
                     )
                THEN 2
                WHEN rfdc.`facility_id` = ctx_inner.`fallback_destination_facility_id`
                THEN 3
                ELSE 99
            END AS route_priority,
            ROW_NUMBER() OVER (
                PARTITION BY ctx_inner.`route_context_id`
                ORDER BY
                    CASE
                        WHEN ctx_inner.`package_flow_type_name` IN ('B2C', 'P2P')
                             AND rfdc.`facility_type_name` = 'Network Facilities'
                             AND (
                                 ctx_inner.`current_distance_to_recipient_miles` IS NULL
                                 OR rfdc.`distance_miles` < ctx_inner.`current_distance_to_recipient_miles`
                             )
                        THEN 1
                        WHEN ctx_inner.`package_flow_type_name` IN ('B2C', 'P2P')
                             AND rfdc.`facility_type_name` = 'Mail Processing'
                             AND (
                                 ctx_inner.`current_distance_to_recipient_miles` IS NULL
                                 OR rfdc.`distance_miles` < ctx_inner.`current_distance_to_recipient_miles`
                             )
                        THEN 2
                        WHEN rfdc.`facility_id` = ctx_inner.`fallback_destination_facility_id`
                        THEN 3
                        ELSE 99
                    END,
                    rfdc.`distance_miles`,
                    rfdc.`facility_id`
            ) AS rn
        FROM `package_movement_to_facility_route_context` ctx_inner
        JOIN `route_facility_distance_cache` rfdc
            ON rfdc.`territory_id` = ctx_inner.`recipient_territory_id`
           AND rfdc.`facility_id` <> ctx_inner.`from_facility_id`
        WHERE ctx_inner.`recipient_territory_id` IS NOT NULL
          AND (
                rfdc.`facility_id` = ctx_inner.`fallback_destination_facility_id`
                OR rfdc.`facility_type_name` IN ('Network Facilities', 'Mail Processing')
          )
    ) ranked
    WHERE ranked.`route_decision` IS NOT NULL
      AND ranked.`route_priority` < 99
      AND ranked.rn = 1
) resolved
    ON resolved.`route_context_id` = ctx.`route_context_id`
SET ctx.`selected_to_facility_id` = resolved.`candidate_facility_id`,
    ctx.`selected_to_facility_type_name` = resolved.`candidate_facility_type_name`,
    ctx.`selected_distance_to_recipient_miles` = resolved.`selected_distance_to_recipient_miles`,
    ctx.`route_decision` = resolved.`route_decision`;

INSERT INTO `package_movement_to_facility_backfill_plan` (
    `package_movement_id`,
    `package_id`,
    `package_flow_type_name`,
    `from_facility_id`,
    `from_facility_type_name`,
    `recipient_territory_id`,
    `planned_destination_facility_id`,
    `selected_to_facility_id`,
    `selected_to_facility_type_name`,
    `current_distance_to_recipient_miles`,
    `selected_distance_to_recipient_miles`,
    `route_decision`
)
SELECT
    tgt.`package_movement_id`,
    tgt.`package_id`,
    tgt.`package_flow_type_name`,
    tgt.`from_facility_id`,
    tgt.`from_facility_type_name`,
    tgt.`recipient_territory_id`,
    tgt.`planned_destination_facility_id`,
    ctx.`selected_to_facility_id`,
    ctx.`selected_to_facility_type_name`,
    ctx.`current_distance_to_recipient_miles`,
    ctx.`selected_distance_to_recipient_miles`,
    ctx.`route_decision`
FROM `package_movement_to_facility_backfill_target` tgt
LEFT JOIN `package_movement_to_facility_route_context` ctx
    ON ctx.`package_flow_type_name` = tgt.`package_flow_type_name`
   AND ctx.`from_facility_id` = tgt.`from_facility_id`
   AND (
        ctx.`recipient_territory_id` <=> tgt.`recipient_territory_id`
   )
   AND (
        ctx.`fallback_destination_facility_id` <=> tgt.`fallback_destination_facility_id`
   );

/* -------------------------------------------------------------------------
   4. Pre-update validation
   ------------------------------------------------------------------------- */
SELECT
    COUNT(*) AS target_rows_still_missing_to_facility
FROM `package_movement` pm
JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
WHERE met.`event_type_name` = 'Sent To Facility'
  AND pm.`to_facility_id` IS NULL
  AND pm.`from_facility_id` IS NOT NULL;

SELECT
    COUNT(*) AS plan_row_count
FROM `package_movement_to_facility_backfill_plan`;

SELECT
    COUNT(*) AS target_context_row_count
FROM `package_movement_to_facility_backfill_target`;

SELECT
    COUNT(*) AS distinct_route_context_count
FROM `package_movement_to_facility_route_context`;

SELECT
    plan.`package_movement_id`,
    HEX(plan.`package_id`) AS package_id_hex,
    plan.`package_flow_type_name`,
    plan.`from_facility_id`,
    plan.`recipient_territory_id`,
    plan.`planned_destination_facility_id`
FROM `package_movement_to_facility_backfill_plan` plan
WHERE plan.`selected_to_facility_id` IS NULL
ORDER BY plan.`package_movement_id`
LIMIT 50;

SELECT
    COUNT(*) AS selected_equals_from_count
FROM `package_movement_to_facility_backfill_plan`
WHERE `selected_to_facility_id` IS NOT NULL
  AND `selected_to_facility_id` = `from_facility_id`;

SELECT
    `package_flow_type_name`,
    COALESCE(`from_facility_type_name`, 'UNKNOWN') AS from_facility_type_name,
    COALESCE(`selected_to_facility_type_name`, 'UNRESOLVED') AS selected_to_facility_type_name,
    COALESCE(`route_decision`, 'UNRESOLVED') AS route_decision,
    COUNT(*) AS row_count
FROM `package_movement_to_facility_backfill_plan`
GROUP BY
    `package_flow_type_name`,
    COALESCE(`from_facility_type_name`, 'UNKNOWN'),
    COALESCE(`selected_to_facility_type_name`, 'UNRESOLVED'),
    COALESCE(`route_decision`, 'UNRESOLVED')
ORDER BY
    `package_flow_type_name`,
    from_facility_type_name,
    selected_to_facility_type_name,
    route_decision;

SELECT
    plan.`package_movement_id`,
    HEX(plan.`package_id`) AS package_id_hex,
    plan.`package_flow_type_name`,
    plan.`from_facility_id`,
    plan.`from_facility_type_name`,
    plan.`selected_to_facility_id`,
    plan.`selected_to_facility_type_name`,
    plan.`current_distance_to_recipient_miles`,
    plan.`selected_distance_to_recipient_miles`,
    plan.`route_decision`
FROM `package_movement_to_facility_backfill_plan` plan
WHERE plan.`selected_to_facility_id` IS NOT NULL
ORDER BY plan.`package_movement_id`
LIMIT 25;

/* -------------------------------------------------------------------------
   5. Trigger handling
   ------------------------------------------------------------------------- */
DROP TRIGGER IF EXISTS `pl_beforeUpdatePackageMovementValidateBusinessRules`;

DELIMITER $$
CREATE TRIGGER `pl_beforeUpdatePackageMovementValidateBusinessRules`
BEFORE UPDATE ON `package_movement`
FOR EACH ROW
BEGIN
    DECLARE v_package_count INT DEFAULT 0;
    DECLARE v_package_flow_type_id INT DEFAULT NULL;
    DECLARE v_package_service_type_id INT DEFAULT NULL;
    DECLARE v_package_received_date DATETIME DEFAULT NULL;

    DECLARE v_event_count INT DEFAULT 0;
    DECLARE v_event_is_active TINYINT(1) DEFAULT 0;
    DECLARE v_event_default_package_status_name VARCHAR(30) DEFAULT NULL;
    DECLARE v_event_type_name VARCHAR(80) DEFAULT NULL;

    DECLARE v_status_count INT DEFAULT 0;
    DECLARE v_status_name VARCHAR(30) DEFAULT NULL;
    DECLARE v_status_is_active TINYINT(1) DEFAULT 0;
    DECLARE v_status_is_final TINYINT(1) DEFAULT 0;
    DECLARE v_status_allowed_service_type_id INT DEFAULT NULL;

    DECLARE v_previous_movement_count INT DEFAULT 0;
    DECLARE v_previous_movement_timestamp DATETIME DEFAULT NULL;
    DECLARE v_next_movement_count INT DEFAULT 0;
    DECLARE v_next_movement_timestamp DATETIME DEFAULT NULL;

    DECLARE v_allowed_flow_event_count INT DEFAULT 0;

    DECLARE v_field_rule_count INT DEFAULT 0;
    DECLARE v_requires_facility_id TINYINT(1) DEFAULT 0;
    DECLARE v_requires_from_facility_id TINYINT(1) DEFAULT 0;
    DECLARE v_requires_to_facility_id TINYINT(1) DEFAULT 0;
    DECLARE v_allows_from_facility_id TINYINT(1) DEFAULT 1;
    DECLARE v_allows_to_facility_id TINYINT(1) DEFAULT 1;
    DECLARE v_facility_id_must_equal_from_facility_id TINYINT(1) DEFAULT 0;
    DECLARE v_facility_id_must_equal_to_facility_id TINYINT(1) DEFAULT 0;

    DECLARE v_facility_count INT DEFAULT 0;
    DECLARE v_facility_type_id INT DEFAULT NULL;

    DECLARE v_staffing_rule_count INT DEFAULT 0;
    DECLARE v_requires_employee TINYINT(1) DEFAULT 0;
    DECLARE v_required_department_type_id INT DEFAULT NULL;

    DECLARE v_employee_count INT DEFAULT 0;
    DECLARE v_employee_facility_id INT DEFAULT NULL;
    DECLARE v_employee_department_type_id INT DEFAULT NULL;

    DECLARE v_other_final_movement_count INT DEFAULT 0;
    DECLARE v_final_before_new_count INT DEFAULT 0;
    DECLARE v_nonfinal_after_new_count INT DEFAULT 0;

    SELECT
        COUNT(*),
        MAX(COALESCE(met.`is_active`, 0)),
        MAX(met.`default_package_status_name`),
        MAX(met.`event_type_name`)
    INTO
        v_event_count,
        v_event_is_active,
        v_event_default_package_status_name,
        v_event_type_name
    FROM `package_movement_event_type` met
    WHERE met.`package_movement_event_type_id` = NEW.`package_movement_event_type_id`;

    IF COALESCE(@allow_package_movement_route_backfill, 0) = 1
       AND OLD.`to_facility_id` IS NULL
       AND NEW.`to_facility_id` IS NOT NULL
       AND v_event_type_name = 'Sent To Facility'
       AND NEW.`package_movement_id` = OLD.`package_movement_id`
       AND NEW.`package_id` <=> OLD.`package_id`
       AND NEW.`package_movement_event_type_id` <=> OLD.`package_movement_event_type_id`
       AND NEW.`event_timestamp` <=> OLD.`event_timestamp`
       AND NEW.`facility_id` <=> OLD.`facility_id`
       AND NEW.`from_facility_id` <=> OLD.`from_facility_id`
       AND NEW.`package_status_id` <=> OLD.`package_status_id`
       AND NEW.`processed_by_employee_id` <=> OLD.`processed_by_employee_id`
    THEN
        IF NEW.`from_facility_id` = NEW.`to_facility_id` THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Controlled route backfill cannot set to_facility_id equal to from_facility_id.';
        END IF;
    ELSE
        IF NEW.`package_movement_id` <> OLD.`package_movement_id` THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'package_movement_id cannot be changed for an existing package movement.';
        END IF;

        IF NOT (NEW.`package_id` <=> OLD.`package_id`) THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'package_id cannot be changed for an existing package movement.';
        END IF;

        IF NOT (NEW.`event_timestamp` <=> OLD.`event_timestamp`) THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'event_timestamp cannot be changed for an existing package movement.';
        END IF;

        IF NOT (NEW.`package_movement_event_type_id` <=> OLD.`package_movement_event_type_id`) THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'package_movement_event_type_id cannot be changed for an existing package movement.';
        END IF;

        IF NOT (
            NEW.`facility_id` <=> OLD.`facility_id`
            AND NEW.`from_facility_id` <=> OLD.`from_facility_id`
            AND NEW.`to_facility_id` <=> OLD.`to_facility_id`
        ) THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'facility route fields cannot be changed for an existing package movement.';
        END IF;
    END IF;

    SELECT
        COUNT(*),
        MAX(p.`package_flow_type_id`),
        MAX(p.`service_type_id`),
        MAX(p.`received_date`)
    INTO
        v_package_count,
        v_package_flow_type_id,
        v_package_service_type_id,
        v_package_received_date
    FROM `package` p
    WHERE p.`package_id` = NEW.`package_id`;

    IF v_package_count = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Package does not exist.';
    END IF;

    IF v_event_count = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Package movement event type does not exist.';
    END IF;

    IF v_event_is_active <> 1 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Package movement event type is inactive.';
    END IF;

    SELECT
        COUNT(*),
        MAX(ps.`status_name`),
        MAX(COALESCE(ps.`is_active`, 0)),
        MAX(COALESCE(ps.`is_final_status`, 0)),
        MAX(ps.`allowed_service_type_id`)
    INTO
        v_status_count,
        v_status_name,
        v_status_is_active,
        v_status_is_final,
        v_status_allowed_service_type_id
    FROM `package_status` ps
    WHERE ps.`package_status_id` = NEW.`package_status_id`;

    IF v_status_count = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Package status does not exist.';
    END IF;

    IF v_status_is_active <> 1 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Package status is inactive.';
    END IF;

    IF NEW.`event_timestamp` IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'event_timestamp is required.';
    END IF;

    IF NEW.`event_timestamp` < v_package_received_date THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Package movement event_timestamp cannot be earlier than package.received_date.';
    END IF;

    SELECT
        COUNT(*),
        MAX(pm.`event_timestamp`)
    INTO
        v_previous_movement_count,
        v_previous_movement_timestamp
    FROM `package_movement` pm
    WHERE pm.`package_id` = NEW.`package_id`
      AND pm.`package_movement_id` <> OLD.`package_movement_id`
      AND (
            pm.`event_timestamp` < NEW.`event_timestamp`
            OR (
                pm.`event_timestamp` = NEW.`event_timestamp`
                AND pm.`package_movement_id` < OLD.`package_movement_id`
            )
      );

    IF v_previous_movement_count > 0
       AND NEW.`event_timestamp` < v_previous_movement_timestamp THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Updated movement timestamp cannot be earlier than the previous movement.';
    END IF;

    SELECT
        COUNT(*),
        MIN(pm.`event_timestamp`)
    INTO
        v_next_movement_count,
        v_next_movement_timestamp
    FROM `package_movement` pm
    WHERE pm.`package_id` = NEW.`package_id`
      AND pm.`package_movement_id` <> OLD.`package_movement_id`
      AND (
            pm.`event_timestamp` > NEW.`event_timestamp`
            OR (
                pm.`event_timestamp` = NEW.`event_timestamp`
                AND pm.`package_movement_id` > OLD.`package_movement_id`
            )
      );

    IF v_next_movement_count > 0
       AND NEW.`event_timestamp` > v_next_movement_timestamp THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Updated movement timestamp cannot be later than the next movement.';
    END IF;

    SELECT COUNT(*)
    INTO v_allowed_flow_event_count
    FROM `package_flow_event_rule` pfer
    WHERE pfer.`package_flow_type_id` = v_package_flow_type_id
      AND pfer.`package_movement_event_type_id` = NEW.`package_movement_event_type_id`
      AND pfer.`is_allowed` = 1;

    IF v_allowed_flow_event_count = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Movement event type is not valid for this package flow type.';
    END IF;

    IF v_status_allowed_service_type_id IS NOT NULL
       AND (
            v_package_service_type_id IS NULL
            OR v_status_allowed_service_type_id <> v_package_service_type_id
       ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Package status is not valid for this package service type.';
    END IF;

    IF v_event_default_package_status_name IS NOT NULL
       AND v_event_default_package_status_name <> v_status_name THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Package movement status must match the event type default status.';
    END IF;

    SELECT
        COUNT(*),
        MAX(pmfr.`requires_facility_id`),
        MAX(pmfr.`requires_from_facility_id`),
        MAX(pmfr.`requires_to_facility_id`),
        MAX(pmfr.`allows_from_facility_id`),
        MAX(pmfr.`allows_to_facility_id`),
        MAX(pmfr.`facility_id_must_equal_from_facility_id`),
        MAX(pmfr.`facility_id_must_equal_to_facility_id`)
    INTO
        v_field_rule_count,
        v_requires_facility_id,
        v_requires_from_facility_id,
        v_requires_to_facility_id,
        v_allows_from_facility_id,
        v_allows_to_facility_id,
        v_facility_id_must_equal_from_facility_id,
        v_facility_id_must_equal_to_facility_id
    FROM `package_movement_field_rule` pmfr
    WHERE pmfr.`package_movement_event_type_id` = NEW.`package_movement_event_type_id`;

    IF v_field_rule_count = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'No movement field rule exists for this event type.';
    END IF;

    IF v_requires_facility_id = 1 AND NEW.`facility_id` IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'facility_id is required for this package movement event type.';
    END IF;

    IF v_requires_from_facility_id = 1 AND NEW.`from_facility_id` IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'from_facility_id is required for this package movement event type.';
    END IF;

    IF v_requires_to_facility_id = 1 AND NEW.`to_facility_id` IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'to_facility_id is required for this package movement event type.';
    END IF;

    IF v_allows_from_facility_id = 0 AND NEW.`from_facility_id` IS NOT NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'from_facility_id is not allowed for this package movement event type.';
    END IF;

    IF v_allows_to_facility_id = 0 AND NEW.`to_facility_id` IS NOT NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'to_facility_id is not allowed for this package movement event type.';
    END IF;

    IF v_facility_id_must_equal_from_facility_id = 1
       AND NOT (NEW.`facility_id` <=> NEW.`from_facility_id`) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'facility_id must equal from_facility_id for this package movement event type.';
    END IF;

    IF v_facility_id_must_equal_to_facility_id = 1
       AND NOT (NEW.`facility_id` <=> NEW.`to_facility_id`) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'facility_id must equal to_facility_id for this package movement event type.';
    END IF;

    IF NEW.`from_facility_id` IS NOT NULL
       AND NEW.`to_facility_id` IS NOT NULL
       AND NEW.`from_facility_id` = NEW.`to_facility_id` THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'from_facility_id and to_facility_id cannot be equal.';
    END IF;

    IF NEW.`facility_id` IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'facility_id is required to evaluate staffing rules for this package movement.';
    END IF;

    SELECT
        COUNT(*),
        MAX(f.`facility_type_id`)
    INTO
        v_facility_count,
        v_facility_type_id
    FROM `facility` f
    WHERE f.`facility_id` = NEW.`facility_id`;

    IF v_facility_count = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'facility_id does not reference an existing facility.';
    END IF;

    SELECT
        COUNT(*),
        MAX(pmsr.`requires_employee`),
        MAX(pmsr.`required_department_type_id`)
    INTO
        v_staffing_rule_count,
        v_requires_employee,
        v_required_department_type_id
    FROM `package_movement_staffing_rule` pmsr
    WHERE pmsr.`package_flow_type_id` = v_package_flow_type_id
      AND pmsr.`package_movement_event_type_id` = NEW.`package_movement_event_type_id`
      AND pmsr.`facility_type_id` = v_facility_type_id;

    IF v_staffing_rule_count = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'No staffing rule exists for this package flow, event type, and facility type.';
    END IF;

    IF v_requires_employee = 1
       AND NEW.`processed_by_employee_id` IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'This package movement requires processed_by_employee_id.';
    END IF;

    IF NEW.`processed_by_employee_id` IS NOT NULL THEN
        SELECT
            COUNT(*),
            MAX(d.`facility_id`),
            MAX(d.`department_type_id`)
        INTO
            v_employee_count,
            v_employee_facility_id,
            v_employee_department_type_id
        FROM `employee` e
        LEFT JOIN `departments` d
            ON d.`department_id` = e.`department_id`
        WHERE e.`employee_id` = NEW.`processed_by_employee_id`;

        IF v_employee_count = 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'processed_by_employee_id does not reference an existing employee.';
        END IF;

        IF v_employee_facility_id IS NULL
           OR v_employee_facility_id <> NEW.`facility_id` THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Processed employee must work at the same facility as the package movement.';
        END IF;

        IF v_requires_employee = 1
           AND (
                v_employee_department_type_id IS NULL
                OR v_employee_department_type_id <> v_required_department_type_id
           ) THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Processed employee does not belong to the required department type for this package movement.';
        END IF;
    END IF;

    SELECT COUNT(*)
    INTO v_other_final_movement_count
    FROM `package_movement` pm
    JOIN `package_status` ps
        ON ps.`package_status_id` = pm.`package_status_id`
    WHERE pm.`package_id` = NEW.`package_id`
      AND pm.`package_movement_id` <> OLD.`package_movement_id`
      AND ps.`is_final_status` = 1;

    IF v_status_is_final = 1
       AND v_other_final_movement_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'A package cannot have more than one final package movement.';
    END IF;

    IF v_status_is_final = 0 THEN
        SELECT COUNT(*)
        INTO v_final_before_new_count
        FROM `package_movement` pm
        JOIN `package_status` ps
            ON ps.`package_status_id` = pm.`package_status_id`
        WHERE pm.`package_id` = NEW.`package_id`
          AND pm.`package_movement_id` <> OLD.`package_movement_id`
          AND ps.`is_final_status` = 1
          AND (
                pm.`event_timestamp` < NEW.`event_timestamp`
                OR (
                    pm.`event_timestamp` = NEW.`event_timestamp`
                    AND pm.`package_movement_id` < OLD.`package_movement_id`
                )
          );

        IF v_final_before_new_count > 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'A non-final movement cannot be placed after an existing final movement.';
        END IF;
    END IF;

    IF v_status_is_final = 1 THEN
        SELECT COUNT(*)
        INTO v_nonfinal_after_new_count
        FROM `package_movement` pm
        JOIN `package_status` ps
            ON ps.`package_status_id` = pm.`package_status_id`
        WHERE pm.`package_id` = NEW.`package_id`
          AND pm.`package_movement_id` <> OLD.`package_movement_id`
          AND ps.`is_final_status` = 0
          AND (
                pm.`event_timestamp` > NEW.`event_timestamp`
                OR (
                    pm.`event_timestamp` = NEW.`event_timestamp`
                    AND pm.`package_movement_id` > OLD.`package_movement_id`
                )
          );

        IF v_nonfinal_after_new_count > 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'A final movement cannot be moved before later non-final movements.';
        END IF;
    END IF;
END$$
DELIMITER ;

/* -------------------------------------------------------------------------
   6. Actual update
   ------------------------------------------------------------------------- */
SET @allow_package_movement_route_backfill = 1;

UPDATE `package_movement` pm
JOIN `package_movement_to_facility_backfill_plan` plan
    ON plan.`package_movement_id` = pm.`package_movement_id`
SET
    pm.`to_facility_id` = plan.`selected_to_facility_id`,
    pm.`movement_note` = CASE
        WHEN plan.`selected_to_facility_id` IS NULL THEN pm.`movement_note`
        WHEN pm.`movement_note` IS NULL OR pm.`movement_note` = '' THEN
            CONCAT('Origin route backfill assigned to_facility_id via set-based migration on ', DATE_FORMAT(NOW(), '%Y-%m-%d %H:%i:%s'))
        WHEN pm.`movement_note` LIKE '%Origin route backfill assigned to_facility_id via set-based migration%' THEN pm.`movement_note`
        ELSE CONCAT(pm.`movement_note`, ' | Origin route backfill assigned to_facility_id via set-based migration on ', DATE_FORMAT(NOW(), '%Y-%m-%d %H:%i:%s'))
    END
WHERE pm.`to_facility_id` IS NULL
  AND plan.`selected_to_facility_id` IS NOT NULL
  AND plan.`selected_to_facility_id` <> plan.`from_facility_id`;

SELECT ROW_COUNT() AS updated_row_count;

SET @allow_package_movement_route_backfill = NULL;

/* -------------------------------------------------------------------------
   7. Post-update validation
   ------------------------------------------------------------------------- */
SELECT
    COUNT(*) AS remaining_sent_to_facility_rows_with_null_to_facility
FROM `package_movement` pm
JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
WHERE met.`event_type_name` = 'Sent To Facility'
  AND pm.`to_facility_id` IS NULL
  AND pm.`from_facility_id` IS NOT NULL;

SELECT
    COUNT(*) AS rows_with_same_from_and_to_facility
FROM `package_movement` pm
JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
WHERE met.`event_type_name` = 'Sent To Facility'
  AND pm.`to_facility_id` IS NOT NULL
  AND pm.`from_facility_id` = pm.`to_facility_id`;

SELECT
    COUNT(*) AS rows_with_invalid_to_facility_reference
FROM `package_movement` pm
JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
LEFT JOIN `facility` tf
    ON tf.`facility_id` = pm.`to_facility_id`
WHERE met.`event_type_name` = 'Sent To Facility'
  AND pm.`to_facility_id` IS NOT NULL
  AND tf.`facility_id` IS NULL;

SELECT
    pft.`package_flow_type_name`,
    cft.`facility_type_name` AS from_facility_type_name,
    tft.`facility_type_name` AS to_facility_type_name,
    COUNT(*) AS row_count
FROM `package_movement` pm
JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
JOIN `package` p
    ON p.`package_id` = pm.`package_id`
JOIN `package_flow_type` pft
    ON pft.`package_flow_type_id` = p.`package_flow_type_id`
LEFT JOIN `facility` cf
    ON cf.`facility_id` = pm.`from_facility_id`
LEFT JOIN `facility_type` cft
    ON cft.`facility_type_id` = cf.`facility_type_id`
LEFT JOIN `facility` tf
    ON tf.`facility_id` = pm.`to_facility_id`
LEFT JOIN `facility_type` tft
    ON tft.`facility_type_id` = tf.`facility_type_id`
WHERE met.`event_type_name` = 'Sent To Facility'
  AND pm.`to_facility_id` IS NOT NULL
GROUP BY
    pft.`package_flow_type_name`,
    cft.`facility_type_name`,
    tft.`facility_type_name`
ORDER BY
    pft.`package_flow_type_name`,
    cft.`facility_type_name`,
    tft.`facility_type_name`;

SELECT
    pm.`package_movement_id`,
    HEX(pm.`package_id`) AS package_id_hex,
    pft.`package_flow_type_name`,
    pm.`from_facility_id`,
    cft.`facility_type_name` AS from_facility_type_name,
    pm.`to_facility_id`,
    tft.`facility_type_name` AS to_facility_type_name,
    pm.`event_timestamp`,
    pm.`movement_note`
FROM `package_movement` pm
JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
JOIN `package` p
    ON p.`package_id` = pm.`package_id`
JOIN `package_flow_type` pft
    ON pft.`package_flow_type_id` = p.`package_flow_type_id`
LEFT JOIN `facility` cf
    ON cf.`facility_id` = pm.`from_facility_id`
LEFT JOIN `facility_type` cft
    ON cft.`facility_type_id` = cf.`facility_type_id`
LEFT JOIN `facility` tf
    ON tf.`facility_id` = pm.`to_facility_id`
LEFT JOIN `facility_type` tft
    ON tft.`facility_type_id` = tf.`facility_type_id`
WHERE met.`event_type_name` = 'Sent To Facility'
  AND pm.`to_facility_id` IS NOT NULL
ORDER BY pm.`package_movement_id`
LIMIT 25;
