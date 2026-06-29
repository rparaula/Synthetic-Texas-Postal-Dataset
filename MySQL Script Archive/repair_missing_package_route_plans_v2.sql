USE `postal_bi_system`;

/*
  repair_missing_package_route_plans_v2.sql

  Purpose:
    - repair only packages currently missing package_route_plan rows
    - derive valid planned origin/destination facilities using existing package-init
      and route-plan backfill business rules
    - insert only valid distinct-facility route plans
    - quarantine unresolved or impossible packages for manual review

  Safety:
    - does not delete packages
    - does not modify package_movement, customer, business, facility, territory, or zip_geo
    - writes only to package_route_plan plus permanent repair audit tables
    - uses set-based SQL only
    - avoids MySQL temporary-table reopen patterns
*/

SET @route_plan_repair_started_at := CURRENT_TIMESTAMP;
SET @route_plan_repair_batch_notes := 'Targeted repair for packages missing package_route_plan rows (hardened v2).';
SET @route_plan_repair_batch_id := NULL;
SET @route_plan_repair_inserted_count := 0;
SET @route_plan_repair_quarantined_count := 0;
SET @route_plan_repair_missing_before := 0;
SET @route_plan_repair_missing_after := 0;
SET @route_plan_repair_prior_running_batch_count := 0;
SET @route_plan_repair_stage_row_count := 0;
SET @route_plan_repair_eligible_but_missing_after_count := 0;
SET @route_plan_repair_batch_status := 'COMPLETED';

CREATE TABLE IF NOT EXISTS `route_plan_repair_batch` (
    `repair_batch_id` BIGINT NOT NULL AUTO_INCREMENT,
    `started_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `completed_at` DATETIME DEFAULT NULL,
    `batch_status` VARCHAR(40) NOT NULL,
    `missing_count_before` INT NOT NULL DEFAULT 0,
    `inserted_count` INT NOT NULL DEFAULT 0,
    `quarantined_count` INT NOT NULL DEFAULT 0,
    `missing_count_after` INT NOT NULL DEFAULT 0,
    `notes` VARCHAR(500) DEFAULT NULL,
    PRIMARY KEY (`repair_batch_id`),
    KEY `idx_route_plan_repair_batch_status` (`batch_status`, `started_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `route_plan_repair_stage` (
    `repair_batch_id` BIGINT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `package_flow_type_id` INT DEFAULT NULL,
    `package_flow_type_name` VARCHAR(30) DEFAULT NULL,
    `service_type_id` INT DEFAULT NULL,
    `service_type_name` VARCHAR(30) DEFAULT NULL,
    `derived_origin_facility_id` INT DEFAULT NULL,
    `derived_origin_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `derived_destination_facility_id` INT DEFAULT NULL,
    `derived_destination_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `latest_package_movement_id` INT DEFAULT NULL,
    `latest_event_type_name` VARCHAR(80) DEFAULT NULL,
    `latest_facility_id` INT DEFAULT NULL,
    `latest_from_facility_id` INT DEFAULT NULL,
    `latest_to_facility_id` INT DEFAULT NULL,
    `repair_action` VARCHAR(30) NOT NULL DEFAULT 'QUARANTINE',
    `repair_reason` VARCHAR(50) NOT NULL DEFAULT 'UNKNOWN_UNREPAIRABLE',
    `route_plan_presence_before_attempt` VARCHAR(30) NOT NULL DEFAULT 'UNKNOWN',
    `final_route_plan_presence` VARCHAR(30) NOT NULL DEFAULT 'UNKNOWN',
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `recipient_customer_id` BINARY(16) DEFAULT NULL,
    `sender_customer_id` BINARY(16) DEFAULT NULL,
    `sender_business_id` BINARY(16) DEFAULT NULL,
    `recipient_territory_id` INT DEFAULT NULL,
    `sender_territory_id` INT DEFAULT NULL,
    `business_territory_id` INT DEFAULT NULL,
    `recipient_zip5` CHAR(5) DEFAULT NULL,
    `sender_zip5` CHAR(5) DEFAULT NULL,
    `business_zip5` CHAR(5) DEFAULT NULL,
    `recipient_preferred_facility_id` INT DEFAULT NULL,
    `sender_preferred_facility_id` INT DEFAULT NULL,
    `business_preferred_facility_id` INT DEFAULT NULL,
    `earliest_package_movement_id` INT DEFAULT NULL,
    `earliest_event_type_name` VARCHAR(80) DEFAULT NULL,
    `earliest_facility_id` INT DEFAULT NULL,
    `earliest_from_facility_id` INT DEFAULT NULL,
    `earliest_to_facility_id` INT DEFAULT NULL,
    `origin_derivation_source` VARCHAR(80) DEFAULT NULL,
    `destination_derivation_source` VARCHAR(80) DEFAULT NULL,
    PRIMARY KEY (`repair_batch_id`, `package_id`),
    KEY `idx_route_plan_repair_stage_action` (`repair_batch_id`, `repair_action`, `repair_reason`),
    KEY `idx_route_plan_repair_stage_origin` (`repair_batch_id`, `derived_origin_facility_id`),
    KEY `idx_route_plan_repair_stage_destination` (`repair_batch_id`, `derived_destination_facility_id`),
    KEY `idx_route_plan_repair_stage_presence` (`repair_batch_id`, `route_plan_presence_before_attempt`, `final_route_plan_presence`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

ALTER TABLE `route_plan_repair_stage`
    ADD COLUMN IF NOT EXISTS `route_plan_presence_before_attempt` VARCHAR(30) NOT NULL DEFAULT 'UNKNOWN' AFTER `repair_reason`,
    ADD COLUMN IF NOT EXISTS `final_route_plan_presence` VARCHAR(30) NOT NULL DEFAULT 'UNKNOWN' AFTER `route_plan_presence_before_attempt`;

SELECT COUNT(*)
INTO @route_plan_repair_prior_running_batch_count
FROM `route_plan_repair_batch`
WHERE `batch_status` = 'RUNNING'
  AND `completed_at` IS NULL;

SELECT COUNT(*)
INTO @route_plan_repair_missing_before
FROM `package` p
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = p.`package_id`
WHERE prp.`package_id` IS NULL;

INSERT INTO `route_plan_repair_batch` (
    `started_at`,
    `batch_status`,
    `missing_count_before`,
    `notes`
)
VALUES (
    @route_plan_repair_started_at,
    'RUNNING',
    @route_plan_repair_missing_before,
    @route_plan_repair_batch_notes
);

SET @route_plan_repair_batch_id := LAST_INSERT_ID();

DROP TEMPORARY TABLE IF EXISTS `tmp_missing_route_plan_packages`;
DROP TEMPORARY TABLE IF EXISTS `tmp_missing_route_plan_movements`;
DROP TEMPORARY TABLE IF EXISTS `tmp_missing_route_plan_first_movement`;
DROP TEMPORARY TABLE IF EXISTS `tmp_missing_route_plan_latest_movement`;
DROP TEMPORARY TABLE IF EXISTS `tmp_route_plan_facility_geo_stage`;
DROP TEMPORARY TABLE IF EXISTS `tmp_route_plan_zip_need_stage`;
DROP TEMPORARY TABLE IF EXISTS `tmp_route_plan_nearest_facility_stage`;

CREATE TEMPORARY TABLE `tmp_missing_route_plan_packages` (
    `package_id` BINARY(16) NOT NULL,
    `package_flow_type_id` INT DEFAULT NULL,
    `package_flow_type_name` VARCHAR(30) DEFAULT NULL,
    `service_type_id` INT DEFAULT NULL,
    `service_type_name` VARCHAR(30) DEFAULT NULL,
    `recipient_customer_id` BINARY(16) DEFAULT NULL,
    `sender_customer_id` BINARY(16) DEFAULT NULL,
    `sender_business_id` BINARY(16) DEFAULT NULL,
    `recipient_territory_id` INT DEFAULT NULL,
    `sender_territory_id` INT DEFAULT NULL,
    `business_territory_id` INT DEFAULT NULL,
    `recipient_zip5` CHAR(5) DEFAULT NULL,
    `sender_zip5` CHAR(5) DEFAULT NULL,
    `business_zip5` CHAR(5) DEFAULT NULL,
    `recipient_preferred_facility_id` INT DEFAULT NULL,
    `sender_preferred_facility_id` INT DEFAULT NULL,
    `business_preferred_facility_id` INT DEFAULT NULL,
    PRIMARY KEY (`package_id`),
    KEY `idx_tmp_missing_route_plan_packages_flow_service` (`package_flow_type_name`, `service_type_name`),
    KEY `idx_tmp_missing_route_plan_packages_recipient_zip5` (`recipient_zip5`),
    KEY `idx_tmp_missing_route_plan_packages_sender_zip5` (`sender_zip5`),
    KEY `idx_tmp_missing_route_plan_packages_business_zip5` (`business_zip5`)
) ENGINE=InnoDB;

INSERT INTO `tmp_missing_route_plan_packages` (
    `package_id`,
    `package_flow_type_id`,
    `package_flow_type_name`,
    `service_type_id`,
    `service_type_name`,
    `recipient_customer_id`,
    `sender_customer_id`,
    `sender_business_id`,
    `recipient_territory_id`,
    `sender_territory_id`,
    `business_territory_id`,
    `recipient_zip5`,
    `sender_zip5`,
    `business_zip5`,
    `recipient_preferred_facility_id`,
    `sender_preferred_facility_id`,
    `business_preferred_facility_id`
)
SELECT
    p.`package_id`,
    p.`package_flow_type_id`,
    pft.`package_flow_type_name`,
    p.`service_type_id`,
    st.`service_type_name`,
    p.`recipient_customer_id`,
    p.`sender_customer_id`,
    p.`sender_business_id`,
    sd.`recipient_territory_id`,
    sd.`sender_territory_id`,
    b.`territory_id` AS `business_territory_id`,
    LEFT(TRIM(COALESCE(rc.`zip_code`, rt.`zip_code`)), 5) AS `recipient_zip5`,
    LEFT(TRIM(COALESCE(sc.`zip_code`, stt.`zip_code`)), 5) AS `sender_zip5`,
    LEFT(TRIM(COALESCE(b.`zip_code`, bt.`zip_code`)), 5) AS `business_zip5`,
    rc.`preferred_facility_id`,
    sc.`preferred_facility_id`,
    b.`preferred_facility_id`
FROM `package` p
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = p.`package_id`
LEFT JOIN `package_flow_type` pft
    ON pft.`package_flow_type_id` = p.`package_flow_type_id`
LEFT JOIN `service_type` st
    ON st.`service_type_id` = p.`service_type_id`
LEFT JOIN `shippingdetails` sd
    ON sd.`package_id` = p.`package_id`
LEFT JOIN `customer` rc
    ON rc.`customer_id` = p.`recipient_customer_id`
LEFT JOIN `customer` sc
    ON sc.`customer_id` = p.`sender_customer_id`
LEFT JOIN `business` b
    ON b.`business_id` = p.`sender_business_id`
LEFT JOIN `territory` rt
    ON rt.`territory_id` = sd.`recipient_territory_id`
LEFT JOIN `territory` stt
    ON stt.`territory_id` = sd.`sender_territory_id`
LEFT JOIN `territory` bt
    ON bt.`territory_id` = b.`territory_id`
WHERE prp.`package_id` IS NULL;

CREATE TEMPORARY TABLE `tmp_missing_route_plan_movements` (
    `package_id` BINARY(16) NOT NULL,
    `package_movement_id` INT NOT NULL,
    `event_timestamp` DATETIME NOT NULL,
    `event_type_name` VARCHAR(80) DEFAULT NULL,
    `facility_id` INT DEFAULT NULL,
    `from_facility_id` INT DEFAULT NULL,
    `to_facility_id` INT DEFAULT NULL,
    `origin_rn` INT NOT NULL,
    `latest_rn` INT NOT NULL,
    PRIMARY KEY (`package_id`, `package_movement_id`),
    KEY `idx_tmp_missing_route_plan_movements_origin` (`package_id`, `origin_rn`),
    KEY `idx_tmp_missing_route_plan_movements_latest` (`package_id`, `latest_rn`)
) ENGINE=InnoDB;

INSERT INTO `tmp_missing_route_plan_movements` (
    `package_id`,
    `package_movement_id`,
    `event_timestamp`,
    `event_type_name`,
    `facility_id`,
    `from_facility_id`,
    `to_facility_id`,
    `origin_rn`,
    `latest_rn`
)
SELECT
    ranked.`package_id`,
    ranked.`package_movement_id`,
    ranked.`event_timestamp`,
    ranked.`event_type_name`,
    ranked.`facility_id`,
    ranked.`from_facility_id`,
    ranked.`to_facility_id`,
    ranked.`origin_rn`,
    ranked.`latest_rn`
FROM (
    SELECT
        pm.`package_id`,
        pm.`package_movement_id`,
        pm.`event_timestamp`,
        met.`event_type_name`,
        pm.`facility_id`,
        pm.`from_facility_id`,
        pm.`to_facility_id`,
        ROW_NUMBER() OVER (
            PARTITION BY pm.`package_id`
            ORDER BY pm.`event_timestamp` ASC, pm.`package_movement_id` ASC
        ) AS `origin_rn`,
        ROW_NUMBER() OVER (
            PARTITION BY pm.`package_id`
            ORDER BY pm.`event_timestamp` DESC, pm.`package_movement_id` DESC
        ) AS `latest_rn`
    FROM `package_movement` pm
    JOIN `tmp_missing_route_plan_packages` mp
        ON mp.`package_id` = pm.`package_id`
    LEFT JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
) ranked;

CREATE TEMPORARY TABLE `tmp_missing_route_plan_first_movement` (
    `package_id` BINARY(16) NOT NULL,
    `package_movement_id` INT NOT NULL,
    `event_type_name` VARCHAR(80) DEFAULT NULL,
    `facility_id` INT DEFAULT NULL,
    `from_facility_id` INT DEFAULT NULL,
    `to_facility_id` INT DEFAULT NULL,
    PRIMARY KEY (`package_id`)
) ENGINE=InnoDB;

INSERT INTO `tmp_missing_route_plan_first_movement` (
    `package_id`,
    `package_movement_id`,
    `event_type_name`,
    `facility_id`,
    `from_facility_id`,
    `to_facility_id`
)
SELECT
    m.`package_id`,
    m.`package_movement_id`,
    m.`event_type_name`,
    m.`facility_id`,
    m.`from_facility_id`,
    m.`to_facility_id`
FROM `tmp_missing_route_plan_movements` m
WHERE m.`origin_rn` = 1;

CREATE TEMPORARY TABLE `tmp_missing_route_plan_latest_movement` (
    `package_id` BINARY(16) NOT NULL,
    `package_movement_id` INT NOT NULL,
    `event_type_name` VARCHAR(80) DEFAULT NULL,
    `facility_id` INT DEFAULT NULL,
    `from_facility_id` INT DEFAULT NULL,
    `to_facility_id` INT DEFAULT NULL,
    PRIMARY KEY (`package_id`)
) ENGINE=InnoDB;

INSERT INTO `tmp_missing_route_plan_latest_movement` (
    `package_id`,
    `package_movement_id`,
    `event_type_name`,
    `facility_id`,
    `from_facility_id`,
    `to_facility_id`
)
SELECT
    m.`package_id`,
    m.`package_movement_id`,
    m.`event_type_name`,
    m.`facility_id`,
    m.`from_facility_id`,
    m.`to_facility_id`
FROM `tmp_missing_route_plan_movements` m
WHERE m.`latest_rn` = 1;

CREATE TEMPORARY TABLE `tmp_route_plan_facility_geo_stage` (
    `facility_id` INT NOT NULL,
    `facility_type_name` VARCHAR(80) NOT NULL,
    `territory_id` INT DEFAULT NULL,
    `facility_zip5` CHAR(5) DEFAULT NULL,
    `latitude` DECIMAL(10,6) DEFAULT NULL,
    `longitude` DECIMAL(10,6) DEFAULT NULL,
    `locker_available_count` INT NOT NULL DEFAULT 0,
    `locker_total_count` INT NOT NULL DEFAULT 0,
    `locker_capable_flag` TINYINT(1) NOT NULL DEFAULT 0,
    PRIMARY KEY (`facility_id`),
    KEY `idx_tmp_route_plan_facility_geo_type` (`facility_type_name`, `facility_zip5`),
    KEY `idx_tmp_route_plan_facility_geo_locker` (`locker_capable_flag`, `facility_zip5`)
) ENGINE=InnoDB;

INSERT INTO `tmp_route_plan_facility_geo_stage` (
    `facility_id`,
    `facility_type_name`,
    `territory_id`,
    `facility_zip5`,
    `latitude`,
    `longitude`,
    `locker_available_count`,
    `locker_total_count`,
    `locker_capable_flag`
)
SELECT
    f.`facility_id`,
    ft.`facility_type_name`,
    f.`territory_id`,
    LEFT(TRIM(f.`zip_code`), 5) AS `facility_zip5`,
    zg.`latitude`,
    zg.`longitude`,
    COALESCE(lockers.`locker_available_count`, 0) AS `locker_available_count`,
    COALESCE(lockers.`locker_total_count`, 0) AS `locker_total_count`,
    CASE
        WHEN COALESCE(lockers.`locker_total_count`, 0) > 0 THEN 1
        ELSE 0
    END AS `locker_capable_flag`
FROM `facility` f
JOIN `facility_type` ft
    ON ft.`facility_type_id` = f.`facility_type_id`
LEFT JOIN `zip_geo` zg
    ON zg.`zip_code` = LEFT(TRIM(f.`zip_code`), 5)
LEFT JOIN (
    SELECT
        ll.`facility_id`,
        SUM(CASE WHEN sl.`locker_status` = 'Available' THEN 1 ELSE 0 END) AS `locker_available_count`,
        COUNT(*) AS `locker_total_count`
    FROM `lockerlocations` ll
    JOIN `smartlocker` sl
        ON sl.`locker_location_id` = ll.`locker_location_id`
    GROUP BY ll.`facility_id`
) lockers
    ON lockers.`facility_id` = f.`facility_id`
WHERE ft.`is_active` = 1
  AND (
      ft.`facility_type_name` IN ('Post Office', 'Mail Processing')
      OR COALESCE(lockers.`locker_total_count`, 0) > 0
  );

CREATE TEMPORARY TABLE `tmp_route_plan_zip_need_stage` (
    `need_code` VARCHAR(24) NOT NULL,
    `zip5` CHAR(5) NOT NULL,
    `territory_id` INT NOT NULL DEFAULT 0,
    `latitude` DECIMAL(10,6) DEFAULT NULL,
    `longitude` DECIMAL(10,6) DEFAULT NULL,
    PRIMARY KEY (`need_code`, `zip5`, `territory_id`)
) ENGINE=InnoDB;

INSERT INTO `tmp_route_plan_zip_need_stage` (
    `need_code`,
    `zip5`,
    `territory_id`,
    `latitude`,
    `longitude`
)
SELECT DISTINCT
    'B2C_NEAR_MP',
    mp.`business_zip5`,
    COALESCE(mp.`business_territory_id`, 0),
    zg.`latitude`,
    zg.`longitude`
FROM `tmp_missing_route_plan_packages` mp
JOIN `zip_geo` zg
    ON zg.`zip_code` = mp.`business_zip5`
WHERE mp.`package_flow_type_name` = 'B2C'
  AND mp.`business_zip5` IS NOT NULL;

INSERT INTO `tmp_route_plan_zip_need_stage` (
    `need_code`,
    `zip5`,
    `territory_id`,
    `latitude`,
    `longitude`
)
SELECT DISTINCT
    'P2P_NEAR_PO',
    mp.`sender_zip5`,
    COALESCE(mp.`sender_territory_id`, 0),
    zg.`latitude`,
    zg.`longitude`
FROM `tmp_missing_route_plan_packages` mp
JOIN `zip_geo` zg
    ON zg.`zip_code` = mp.`sender_zip5`
WHERE mp.`package_flow_type_name` = 'P2P'
  AND mp.`sender_zip5` IS NOT NULL;

INSERT INTO `tmp_route_plan_zip_need_stage` (
    `need_code`,
    `zip5`,
    `territory_id`,
    `latitude`,
    `longitude`
)
SELECT DISTINCT
    'RECIP_NEAR_PO',
    mp.`recipient_zip5`,
    COALESCE(mp.`recipient_territory_id`, 0),
    zg.`latitude`,
    zg.`longitude`
FROM `tmp_missing_route_plan_packages` mp
JOIN `zip_geo` zg
    ON zg.`zip_code` = mp.`recipient_zip5`
WHERE mp.`recipient_zip5` IS NOT NULL
  AND mp.`service_type_name` IN ('Delivery', 'Pickup', 'SmartLocker');

INSERT INTO `tmp_route_plan_zip_need_stage` (
    `need_code`,
    `zip5`,
    `territory_id`,
    `latitude`,
    `longitude`
)
SELECT DISTINCT
    'RECIP_NEAR_LOCKER',
    mp.`recipient_zip5`,
    COALESCE(mp.`recipient_territory_id`, 0),
    zg.`latitude`,
    zg.`longitude`
FROM `tmp_missing_route_plan_packages` mp
JOIN `zip_geo` zg
    ON zg.`zip_code` = mp.`recipient_zip5`
WHERE mp.`recipient_zip5` IS NOT NULL
  AND mp.`service_type_name` = 'SmartLocker';

CREATE TEMPORARY TABLE `tmp_route_plan_nearest_facility_stage` (
    `need_code` VARCHAR(24) NOT NULL,
    `zip5` CHAR(5) NOT NULL,
    `territory_id` INT NOT NULL DEFAULT 0,
    `facility_id` INT NOT NULL,
    `facility_type_name` VARCHAR(80) NOT NULL,
    `distance_meters` DECIMAL(18,4) DEFAULT NULL,
    `locker_available_count` INT NOT NULL DEFAULT 0,
    `candidate_rank` INT NOT NULL,
    PRIMARY KEY (`need_code`, `zip5`, `territory_id`, `candidate_rank`),
    KEY `idx_tmp_route_plan_nearest_facility_stage_facility` (`facility_id`)
) ENGINE=InnoDB;

INSERT INTO `tmp_route_plan_nearest_facility_stage` (
    `need_code`,
    `zip5`,
    `territory_id`,
    `facility_id`,
    `facility_type_name`,
    `distance_meters`,
    `locker_available_count`,
    `candidate_rank`
)
SELECT
    ranked.`need_code`,
    ranked.`zip5`,
    ranked.`territory_id`,
    ranked.`facility_id`,
    ranked.`facility_type_name`,
    ranked.`distance_meters`,
    ranked.`locker_available_count`,
    ranked.`candidate_rank`
FROM (
    SELECT
        zn.`need_code`,
        zn.`zip5`,
        zn.`territory_id`,
        fg.`facility_id`,
        fg.`facility_type_name`,
        CASE
            WHEN zn.`latitude` IS NOT NULL
             AND zn.`longitude` IS NOT NULL
             AND fg.`latitude` IS NOT NULL
             AND fg.`longitude` IS NOT NULL THEN
                ST_Distance_Sphere(
                    POINT(fg.`longitude`, fg.`latitude`),
                    POINT(zn.`longitude`, zn.`latitude`)
                )
            ELSE NULL
        END AS `distance_meters`,
        fg.`locker_available_count`,
        ROW_NUMBER() OVER (
            PARTITION BY zn.`need_code`, zn.`zip5`, zn.`territory_id`
            ORDER BY
                CASE
                    WHEN zn.`territory_id` <> 0 AND fg.`territory_id` = zn.`territory_id` THEN 0
                    ELSE 1
                END,
                CASE
                    WHEN zn.`latitude` IS NOT NULL
                     AND zn.`longitude` IS NOT NULL
                     AND fg.`latitude` IS NOT NULL
                     AND fg.`longitude` IS NOT NULL THEN
                        ST_Distance_Sphere(
                            POINT(fg.`longitude`, fg.`latitude`),
                            POINT(zn.`longitude`, zn.`latitude`)
                        )
                    ELSE NULL
                END,
                fg.`facility_id`
        ) AS `candidate_rank`
    FROM `tmp_route_plan_zip_need_stage` zn
    JOIN `tmp_route_plan_facility_geo_stage` fg
        ON (
            zn.`need_code` = 'B2C_NEAR_MP'
            AND fg.`facility_type_name` = 'Mail Processing'
        ) OR (
            zn.`need_code` IN ('P2P_NEAR_PO', 'RECIP_NEAR_PO')
            AND fg.`facility_type_name` = 'Post Office'
        ) OR (
            zn.`need_code` = 'RECIP_NEAR_LOCKER'
            AND fg.`facility_type_name` = 'Post Office'
            AND fg.`locker_capable_flag` = 1
            AND fg.`locker_available_count` > 0
        )
) ranked
WHERE ranked.`candidate_rank` = 1;

DELETE FROM `route_plan_repair_stage`
WHERE `repair_batch_id` = @route_plan_repair_batch_id;

INSERT INTO `route_plan_repair_stage` (
    `repair_batch_id`,
    `package_id`,
    `package_flow_type_id`,
    `package_flow_type_name`,
    `service_type_id`,
    `service_type_name`,
    `latest_package_movement_id`,
    `latest_event_type_name`,
    `latest_facility_id`,
    `latest_from_facility_id`,
    `latest_to_facility_id`,
    `repair_action`,
    `repair_reason`,
    `route_plan_presence_before_attempt`,
    `final_route_plan_presence`,
    `recipient_customer_id`,
    `sender_customer_id`,
    `sender_business_id`,
    `recipient_territory_id`,
    `sender_territory_id`,
    `business_territory_id`,
    `recipient_zip5`,
    `sender_zip5`,
    `business_zip5`,
    `recipient_preferred_facility_id`,
    `sender_preferred_facility_id`,
    `business_preferred_facility_id`,
    `earliest_package_movement_id`,
    `earliest_event_type_name`,
    `earliest_facility_id`,
    `earliest_from_facility_id`,
    `earliest_to_facility_id`
)
SELECT
    @route_plan_repair_batch_id,
    mp.`package_id`,
    mp.`package_flow_type_id`,
    mp.`package_flow_type_name`,
    mp.`service_type_id`,
    mp.`service_type_name`,
    lm.`package_movement_id`,
    lm.`event_type_name`,
    lm.`facility_id`,
    lm.`from_facility_id`,
    lm.`to_facility_id`,
    CASE
        WHEN prp.`package_id` IS NULL THEN 'QUARANTINE'
        ELSE 'SKIP_ALREADY_EXISTS'
    END,
    CASE
        WHEN prp.`package_id` IS NULL THEN 'UNKNOWN_UNREPAIRABLE'
        ELSE 'ALREADY_HAS_ROUTE_PLAN'
    END,
    CASE
        WHEN prp.`package_id` IS NULL THEN 'MISSING_BEFORE_ATTEMPT'
        ELSE 'ALREADY_EXISTED_BEFORE_ATTEMPT'
    END,
    CASE
        WHEN prp.`package_id` IS NULL THEN 'NOT_PRESENT_AFTER_ATTEMPT'
        ELSE 'PRESENT_AFTER_ATTEMPT'
    END,
    mp.`recipient_customer_id`,
    mp.`sender_customer_id`,
    mp.`sender_business_id`,
    mp.`recipient_territory_id`,
    mp.`sender_territory_id`,
    mp.`business_territory_id`,
    mp.`recipient_zip5`,
    mp.`sender_zip5`,
    mp.`business_zip5`,
    mp.`recipient_preferred_facility_id`,
    mp.`sender_preferred_facility_id`,
    mp.`business_preferred_facility_id`,
    fm.`package_movement_id`,
    fm.`event_type_name`,
    fm.`facility_id`,
    fm.`from_facility_id`,
    fm.`to_facility_id`
FROM `tmp_missing_route_plan_packages` mp
LEFT JOIN `tmp_missing_route_plan_latest_movement` lm
    ON lm.`package_id` = mp.`package_id`
LEFT JOIN `tmp_missing_route_plan_first_movement` fm
    ON fm.`package_id` = mp.`package_id`
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = mp.`package_id`;

SELECT COUNT(*)
INTO @route_plan_repair_stage_row_count
FROM `route_plan_repair_stage`
WHERE `repair_batch_id` = @route_plan_repair_batch_id;

/* ---------------------------------------------------------------------- */
/* Origin derivation                                                      */
/* ---------------------------------------------------------------------- */

UPDATE `route_plan_repair_stage` s
JOIN `tmp_route_plan_facility_geo_stage` fg
    ON fg.`facility_id` = s.`business_preferred_facility_id`
SET
    s.`derived_origin_facility_id` = s.`business_preferred_facility_id`,
    s.`origin_derivation_source` = 'B2C_BUSINESS_PREFERRED_MAIL_PROCESSING'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`package_flow_type_name` = 'B2C'
  AND s.`derived_origin_facility_id` IS NULL
  AND fg.`facility_type_name` = 'Mail Processing';

UPDATE `route_plan_repair_stage` s
JOIN `tmp_route_plan_facility_geo_stage` fg
    ON fg.`facility_id` = s.`sender_preferred_facility_id`
SET
    s.`derived_origin_facility_id` = s.`sender_preferred_facility_id`,
    s.`origin_derivation_source` = 'P2P_SENDER_PREFERRED_POST_OFFICE'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`package_flow_type_name` = 'P2P'
  AND s.`derived_origin_facility_id` IS NULL
  AND fg.`facility_type_name` = 'Post Office';

UPDATE `route_plan_repair_stage` s
JOIN `tmp_route_plan_facility_geo_stage` fg
    ON fg.`facility_id` = s.`earliest_facility_id`
SET
    s.`derived_origin_facility_id` = s.`earliest_facility_id`,
    s.`origin_derivation_source` = 'EARLIEST_MOVEMENT_FACILITY'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`derived_origin_facility_id` IS NULL
  AND (
      (s.`package_flow_type_name` = 'B2C' AND fg.`facility_type_name` = 'Mail Processing')
      OR (s.`package_flow_type_name` = 'P2P' AND fg.`facility_type_name` = 'Post Office')
  );

UPDATE `route_plan_repair_stage` s
JOIN `tmp_route_plan_facility_geo_stage` fg
    ON fg.`facility_id` = s.`earliest_from_facility_id`
SET
    s.`derived_origin_facility_id` = s.`earliest_from_facility_id`,
    s.`origin_derivation_source` = 'EARLIEST_MOVEMENT_FROM_FACILITY'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`derived_origin_facility_id` IS NULL
  AND (
      (s.`package_flow_type_name` = 'B2C' AND fg.`facility_type_name` = 'Mail Processing')
      OR (s.`package_flow_type_name` = 'P2P' AND fg.`facility_type_name` = 'Post Office')
  );

UPDATE `route_plan_repair_stage` s
JOIN `tmp_route_plan_nearest_facility_stage` nz
    ON nz.`need_code` = 'B2C_NEAR_MP'
   AND nz.`zip5` = s.`business_zip5`
   AND nz.`territory_id` = COALESCE(s.`business_territory_id`, 0)
   AND nz.`candidate_rank` = 1
SET
    s.`derived_origin_facility_id` = nz.`facility_id`,
    s.`origin_derivation_source` = 'B2C_NEAREST_MAIL_PROCESSING'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`package_flow_type_name` = 'B2C'
  AND s.`derived_origin_facility_id` IS NULL;

UPDATE `route_plan_repair_stage` s
JOIN `tmp_route_plan_nearest_facility_stage` nz
    ON nz.`need_code` = 'P2P_NEAR_PO'
   AND nz.`zip5` = s.`sender_zip5`
   AND nz.`territory_id` = COALESCE(s.`sender_territory_id`, 0)
   AND nz.`candidate_rank` = 1
SET
    s.`derived_origin_facility_id` = nz.`facility_id`,
    s.`origin_derivation_source` = 'P2P_NEAREST_POST_OFFICE'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`package_flow_type_name` = 'P2P'
  AND s.`derived_origin_facility_id` IS NULL;

/* ---------------------------------------------------------------------- */
/* Destination derivation                                                 */
/* ---------------------------------------------------------------------- */

UPDATE `route_plan_repair_stage` s
JOIN `tmp_route_plan_facility_geo_stage` fg
    ON fg.`facility_id` = s.`recipient_preferred_facility_id`
SET
    s.`derived_destination_facility_id` = s.`recipient_preferred_facility_id`,
    s.`destination_derivation_source` = 'RECIPIENT_PREFERRED_POST_OFFICE'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`service_type_name` IN ('Delivery', 'Pickup')
  AND s.`derived_destination_facility_id` IS NULL
  AND fg.`facility_type_name` = 'Post Office';

UPDATE `route_plan_repair_stage` s
JOIN `package_to_locker` ptl
    ON ptl.`package_id` = s.`package_id`
JOIN `lockerassignment` la
    ON la.`locker_assignment_id` = ptl.`locker_assignment_id`
JOIN `smartlocker` sl
    ON sl.`locker_id` = la.`locker_id`
JOIN `lockerlocations` ll
    ON ll.`locker_location_id` = sl.`locker_location_id`
JOIN `facility` f
    ON f.`facility_id` = ll.`facility_id`
JOIN `facility_type` ft
    ON ft.`facility_type_id` = f.`facility_type_id`
SET
    s.`derived_destination_facility_id` = ll.`facility_id`,
    s.`destination_derivation_source` = 'PACKAGE_LOCKER_ASSIGNED_FACILITY'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`service_type_name` = 'SmartLocker'
  AND s.`derived_destination_facility_id` IS NULL
  AND ft.`facility_type_name` = 'Post Office';

UPDATE `route_plan_repair_stage` s
JOIN `tmp_route_plan_facility_geo_stage` fg
    ON fg.`facility_id` = s.`recipient_preferred_facility_id`
SET
    s.`derived_destination_facility_id` = s.`recipient_preferred_facility_id`,
    s.`destination_derivation_source` = 'SMARTLOCKER_RECIPIENT_PREFERRED_FACILITY'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`service_type_name` = 'SmartLocker'
  AND s.`derived_destination_facility_id` IS NULL
  AND fg.`facility_type_name` = 'Post Office'
  AND fg.`locker_capable_flag` = 1
  AND fg.`locker_available_count` > 0;

UPDATE `route_plan_repair_stage` s
JOIN `tmp_route_plan_nearest_facility_stage` nz
    ON nz.`need_code` = 'RECIP_NEAR_PO'
   AND nz.`zip5` = s.`recipient_zip5`
   AND nz.`territory_id` = COALESCE(s.`recipient_territory_id`, 0)
   AND nz.`candidate_rank` = 1
SET
    s.`derived_destination_facility_id` = nz.`facility_id`,
    s.`destination_derivation_source` = 'RECIPIENT_NEAREST_POST_OFFICE'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`service_type_name` IN ('Delivery', 'Pickup')
  AND s.`derived_destination_facility_id` IS NULL;

UPDATE `route_plan_repair_stage` s
JOIN `tmp_route_plan_nearest_facility_stage` nz
    ON nz.`need_code` = 'RECIP_NEAR_LOCKER'
   AND nz.`zip5` = s.`recipient_zip5`
   AND nz.`territory_id` = COALESCE(s.`recipient_territory_id`, 0)
   AND nz.`candidate_rank` = 1
SET
    s.`derived_destination_facility_id` = nz.`facility_id`,
    s.`destination_derivation_source` = 'SMARTLOCKER_NEAREST_LOCKER_CAPABLE_FACILITY'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`service_type_name` = 'SmartLocker'
  AND s.`derived_destination_facility_id` IS NULL;

UPDATE `route_plan_repair_stage` s
JOIN `tmp_route_plan_nearest_facility_stage` nz
    ON nz.`need_code` = 'RECIP_NEAR_PO'
   AND nz.`zip5` = s.`recipient_zip5`
   AND nz.`territory_id` = COALESCE(s.`recipient_territory_id`, 0)
   AND nz.`candidate_rank` = 1
SET
    s.`derived_destination_facility_id` = nz.`facility_id`,
    s.`destination_derivation_source` = 'SMARTLOCKER_FALLBACK_POST_OFFICE'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`service_type_name` = 'SmartLocker'
  AND s.`derived_destination_facility_id` IS NULL;

/* ---------------------------------------------------------------------- */
/* Facility-type lookup and classification                                */
/* ---------------------------------------------------------------------- */

UPDATE `route_plan_repair_stage` s
JOIN `facility` f
    ON f.`facility_id` = s.`derived_origin_facility_id`
JOIN `facility_type` ft
    ON ft.`facility_type_id` = f.`facility_type_id`
SET
    s.`derived_origin_facility_type_name` = ft.`facility_type_name`
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`derived_origin_facility_id` IS NOT NULL;

UPDATE `route_plan_repair_stage` s
JOIN `facility` f
    ON f.`facility_id` = s.`derived_destination_facility_id`
JOIN `facility_type` ft
    ON ft.`facility_type_id` = f.`facility_type_id`
SET
    s.`derived_destination_facility_type_name` = ft.`facility_type_name`
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`derived_destination_facility_id` IS NOT NULL;

UPDATE `route_plan_repair_stage` s
SET
    s.`repair_action` = 'QUARANTINE',
    s.`repair_reason` = 'INVALID_ORIGIN_FACILITY_TYPE'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`repair_reason` = 'UNKNOWN_UNREPAIRABLE'
  AND (
      (s.`package_flow_type_name` = 'B2C' AND s.`business_preferred_facility_id` IS NOT NULL)
      OR (s.`package_flow_type_name` = 'P2P' AND s.`sender_preferred_facility_id` IS NOT NULL)
  )
  AND s.`origin_derivation_source` IS NULL
  AND EXISTS (
      SELECT 1
      FROM `facility` f
      JOIN `facility_type` ft
          ON ft.`facility_type_id` = f.`facility_type_id`
      WHERE f.`facility_id` = CASE
          WHEN s.`package_flow_type_name` = 'B2C' THEN s.`business_preferred_facility_id`
          ELSE s.`sender_preferred_facility_id`
      END
        AND (
            (s.`package_flow_type_name` = 'B2C' AND ft.`facility_type_name` <> 'Mail Processing')
            OR (s.`package_flow_type_name` = 'P2P' AND ft.`facility_type_name` <> 'Post Office')
        )
  );

UPDATE `route_plan_repair_stage` s
SET
    s.`repair_action` = 'QUARANTINE',
    s.`repair_reason` = 'MISSING_ORIGIN_FACILITY'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`repair_reason` = 'UNKNOWN_UNREPAIRABLE'
  AND (
      (s.`package_flow_type_name` = 'B2C' AND s.`business_preferred_facility_id` IS NOT NULL)
      OR (s.`package_flow_type_name` = 'P2P' AND s.`sender_preferred_facility_id` IS NOT NULL)
  )
  AND s.`origin_derivation_source` IS NULL
  AND NOT EXISTS (
      SELECT 1
      FROM `facility` f
      WHERE f.`facility_id` = CASE
          WHEN s.`package_flow_type_name` = 'B2C' THEN s.`business_preferred_facility_id`
          ELSE s.`sender_preferred_facility_id`
      END
  );

UPDATE `route_plan_repair_stage` s
SET
    s.`repair_action` = 'QUARANTINE',
    s.`repair_reason` = 'INVALID_DESTINATION_FACILITY_TYPE'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`repair_reason` = 'UNKNOWN_UNREPAIRABLE'
  AND s.`recipient_preferred_facility_id` IS NOT NULL
  AND s.`destination_derivation_source` IS NULL
  AND EXISTS (
      SELECT 1
      FROM `facility` f
      JOIN `facility_type` ft
          ON ft.`facility_type_id` = f.`facility_type_id`
      WHERE f.`facility_id` = s.`recipient_preferred_facility_id`
        AND ft.`facility_type_name` <> 'Post Office'
  );

UPDATE `route_plan_repair_stage` s
SET
    s.`repair_action` = 'QUARANTINE',
    s.`repair_reason` = 'MISSING_DESTINATION_FACILITY'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`repair_reason` = 'UNKNOWN_UNREPAIRABLE'
  AND s.`recipient_preferred_facility_id` IS NOT NULL
  AND s.`destination_derivation_source` IS NULL
  AND NOT EXISTS (
      SELECT 1
      FROM `facility` f
      WHERE f.`facility_id` = s.`recipient_preferred_facility_id`
  );

UPDATE `route_plan_repair_stage` s
SET
    s.`repair_action` = 'QUARANTINE',
    s.`repair_reason` = 'MISSING_ORIGIN_FACILITY'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`repair_reason` = 'UNKNOWN_UNREPAIRABLE'
  AND s.`derived_origin_facility_id` IS NULL;

UPDATE `route_plan_repair_stage` s
SET
    s.`repair_action` = 'QUARANTINE',
    s.`repair_reason` = 'MISSING_DESTINATION_FACILITY'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`repair_reason` = 'UNKNOWN_UNREPAIRABLE'
  AND s.`derived_origin_facility_id` IS NOT NULL
  AND s.`derived_destination_facility_id` IS NULL;

UPDATE `route_plan_repair_stage` s
SET
    s.`repair_action` = 'QUARANTINE',
    s.`repair_reason` = 'INVALID_ORIGIN_FACILITY_TYPE'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`repair_reason` = 'UNKNOWN_UNREPAIRABLE'
  AND s.`derived_origin_facility_id` IS NOT NULL
  AND (
      (s.`package_flow_type_name` = 'B2C' AND COALESCE(s.`derived_origin_facility_type_name`, '') <> 'Mail Processing')
      OR (s.`package_flow_type_name` = 'P2P' AND COALESCE(s.`derived_origin_facility_type_name`, '') <> 'Post Office')
  );

UPDATE `route_plan_repair_stage` s
SET
    s.`repair_action` = 'QUARANTINE',
    s.`repair_reason` = 'INVALID_DESTINATION_FACILITY_TYPE'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`repair_reason` = 'UNKNOWN_UNREPAIRABLE'
  AND s.`derived_destination_facility_id` IS NOT NULL
  AND COALESCE(s.`derived_destination_facility_type_name`, '') <> 'Post Office';

UPDATE `route_plan_repair_stage` s
SET
    s.`repair_action` = 'QUARANTINE',
    s.`repair_reason` = 'ORIGIN_DESTINATION_SAME'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`repair_reason` = 'UNKNOWN_UNREPAIRABLE'
  AND s.`derived_origin_facility_id` IS NOT NULL
  AND s.`derived_origin_facility_id` = s.`derived_destination_facility_id`;

UPDATE `route_plan_repair_stage` s
SET
    s.`repair_action` = 'INSERT_ROUTE_PLAN',
    s.`repair_reason` = 'VALID_DISTINCT_ORIGIN_DESTINATION'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`repair_reason` = 'UNKNOWN_UNREPAIRABLE'
  AND s.`derived_origin_facility_id` IS NOT NULL
  AND s.`derived_destination_facility_id` IS NOT NULL
  AND s.`derived_origin_facility_id` <> s.`derived_destination_facility_id`
  AND (
      (s.`package_flow_type_name` = 'B2C' AND s.`derived_origin_facility_type_name` = 'Mail Processing')
      OR (s.`package_flow_type_name` = 'P2P' AND s.`derived_origin_facility_type_name` = 'Post Office')
  )
  AND s.`derived_destination_facility_type_name` = 'Post Office';

UPDATE `route_plan_repair_stage` s
SET
    s.`repair_action` = 'QUARANTINE',
    s.`repair_reason` = 'UNKNOWN_UNREPAIRABLE'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND s.`repair_action` NOT IN ('INSERT_ROUTE_PLAN', 'SKIP_ALREADY_EXISTS')
  AND s.`repair_reason` NOT IN (
      'MISSING_ORIGIN_FACILITY',
      'MISSING_DESTINATION_FACILITY',
      'INVALID_ORIGIN_FACILITY_TYPE',
      'INVALID_DESTINATION_FACILITY_TYPE',
      'ORIGIN_DESTINATION_SAME',
      'ALREADY_HAS_ROUTE_PLAN'
  );

START TRANSACTION;

INSERT INTO `package_route_plan` (
    `package_id`,
    `planned_origin_facility_id`,
    `planned_destination_facility_id`,
    `selection_source`,
    `selected_at`
)
SELECT
    s.`package_id`,
    s.`derived_origin_facility_id`,
    s.`derived_destination_facility_id`,
    'TARGETED_REPAIR_V2',
    @route_plan_repair_started_at
FROM `route_plan_repair_stage` s
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = s.`package_id`
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`repair_action` = 'INSERT_ROUTE_PLAN'
  AND s.`repair_reason` = 'VALID_DISTINCT_ORIGIN_DESTINATION'
  AND prp.`package_id` IS NULL;

SET @route_plan_repair_inserted_count := ROW_COUNT();

UPDATE `route_plan_repair_stage` s
JOIN `package_route_plan` prp
    ON prp.`package_id` = s.`package_id`
SET
    s.`final_route_plan_presence` = 'PRESENT_AFTER_ATTEMPT'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id;

UPDATE `route_plan_repair_stage` s
SET
    s.`final_route_plan_presence` = 'NOT_PRESENT_AFTER_ATTEMPT'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`final_route_plan_presence` <> 'PRESENT_AFTER_ATTEMPT';

UPDATE `route_plan_repair_stage` s
JOIN `package_route_plan` prp
    ON prp.`package_id` = s.`package_id`
SET
    s.`repair_action` = 'SKIP_ALREADY_EXISTS',
    s.`repair_reason` = 'ALREADY_HAS_ROUTE_PLAN'
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND s.`repair_action` = 'INSERT_ROUTE_PLAN'
  AND s.`repair_reason` = 'VALID_DISTINCT_ORIGIN_DESTINATION';

SELECT COUNT(*)
INTO @route_plan_repair_missing_after
FROM `package` p
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = p.`package_id`
WHERE prp.`package_id` IS NULL;

SELECT COUNT(*)
INTO @route_plan_repair_quarantined_count
FROM `route_plan_repair_stage`
WHERE `repair_batch_id` = @route_plan_repair_batch_id
  AND `repair_action` = 'QUARANTINE';

SELECT COUNT(*)
INTO @route_plan_repair_eligible_but_missing_after_count
FROM `route_plan_repair_stage`
WHERE `repair_batch_id` = @route_plan_repair_batch_id
  AND `route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND `origin_derivation_source` IS NOT NULL
  AND `destination_derivation_source` IS NOT NULL
  AND `final_route_plan_presence` = 'NOT_PRESENT_AFTER_ATTEMPT';

SET @route_plan_repair_batch_status := CASE
    WHEN @route_plan_repair_eligible_but_missing_after_count > 0 THEN 'COMPLETED_WITH_WARNINGS'
    WHEN @route_plan_repair_prior_running_batch_count > 0 THEN 'COMPLETED_WITH_WARNINGS'
    ELSE 'COMPLETED'
END;

UPDATE `route_plan_repair_batch`
SET
    `completed_at` = CURRENT_TIMESTAMP,
    `batch_status` = @route_plan_repair_batch_status,
    `inserted_count` = @route_plan_repair_inserted_count,
    `quarantined_count` = @route_plan_repair_quarantined_count,
    `missing_count_after` = @route_plan_repair_missing_after
WHERE `repair_batch_id` = @route_plan_repair_batch_id;

COMMIT;

/* ---------------------------------------------------------------------- */
/* Validation reports                                                      */
/* ---------------------------------------------------------------------- */

SELECT
    @route_plan_repair_batch_id AS `repair_batch_id`,
    @route_plan_repair_prior_running_batch_count AS `prior_running_batch_count`,
    @route_plan_repair_stage_row_count AS `staged_package_count`,
    @route_plan_repair_missing_before AS `missing_route_plan_count_before`,
    @route_plan_repair_inserted_count AS `inserted_count`,
    @route_plan_repair_quarantined_count AS `quarantined_count`,
    @route_plan_repair_missing_after AS `missing_route_plan_count_after`,
    @route_plan_repair_eligible_but_missing_after_count AS `eligible_but_missing_after_count`,
    @route_plan_repair_batch_status AS `batch_status`;

SELECT
    `repair_batch_id`,
    `started_at`,
    `batch_status`,
    `missing_count_before`,
    `inserted_count`,
    `quarantined_count`,
    `missing_count_after`,
    `notes`
FROM `route_plan_repair_batch`
WHERE `batch_status` = 'RUNNING'
  AND `completed_at` IS NULL
ORDER BY `started_at`;

SELECT
    COUNT(*) AS `missing_route_plan_count`
FROM `package` p
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = p.`package_id`
WHERE prp.`package_id` IS NULL;

SELECT
    `repair_action`,
    `repair_reason`,
    `final_route_plan_presence`,
    COUNT(*) AS `package_count`
FROM `route_plan_repair_stage`
WHERE `repair_batch_id` = @route_plan_repair_batch_id
GROUP BY `repair_action`, `repair_reason`, `final_route_plan_presence`
ORDER BY `repair_action`, `repair_reason`, `final_route_plan_presence`;

SELECT
    HEX(`package_id`) AS `package_id_hex`,
    `package_flow_type_name`,
    `service_type_name`,
    `derived_origin_facility_id`,
    `derived_origin_facility_type_name`,
    `derived_destination_facility_id`,
    `derived_destination_facility_type_name`,
    `latest_event_type_name`,
    `latest_facility_id`,
    `latest_from_facility_id`,
    `latest_to_facility_id`,
    `repair_reason`
FROM `route_plan_repair_stage`
WHERE `repair_batch_id` = @route_plan_repair_batch_id
  AND `repair_action` = 'QUARANTINE'
ORDER BY `repair_reason`, `package_id_hex`;

SELECT
    HEX(`package_id`) AS `package_id_hex`,
    `package_flow_type_name`,
    `service_type_name`,
    `derived_origin_facility_id`,
    `derived_destination_facility_id`,
    `origin_derivation_source`,
    `destination_derivation_source`
FROM `route_plan_repair_stage`
WHERE `repair_batch_id` = @route_plan_repair_batch_id
  AND `derived_origin_facility_id` IS NOT NULL
  AND `derived_origin_facility_id` = `derived_destination_facility_id`
ORDER BY `package_id_hex`;

SELECT
    HEX(s.`package_id`) AS `package_id_hex`,
    s.`repair_action`,
    s.`repair_reason`,
    s.`route_plan_presence_before_attempt`,
    s.`final_route_plan_presence`,
    s.`derived_origin_facility_id`,
    s.`derived_destination_facility_id`,
    prp.`planned_origin_facility_id`,
    prp.`planned_destination_facility_id`,
    prp.`selection_source`,
    prp.`selected_at`
FROM `route_plan_repair_stage` s
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = s.`package_id`
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
ORDER BY `package_id_hex`;

SELECT
    COUNT(*) AS `batch_scoped_invalid_distinct_facility_count`
FROM `package_route_plan` prp
JOIN `route_plan_repair_stage` s
    ON s.`package_id` = prp.`package_id`
WHERE s.`repair_batch_id` = @route_plan_repair_batch_id
  AND prp.`planned_origin_facility_id` = prp.`planned_destination_facility_id`;

SELECT
    COUNT(*) AS `eligible_but_still_missing_after_reconciliation_count`
FROM `route_plan_repair_stage`
WHERE `repair_batch_id` = @route_plan_repair_batch_id
  AND `route_plan_presence_before_attempt` = 'MISSING_BEFORE_ATTEMPT'
  AND `origin_derivation_source` IS NOT NULL
  AND `destination_derivation_source` IS NOT NULL
  AND `final_route_plan_presence` = 'NOT_PRESENT_AFTER_ATTEMPT';

/* Same preflight query used by sim_StartLifecycleBatch for missing route plans. */
SELECT
    COUNT(*) AS `simulation_preflight_missing_route_plan_count`
FROM `package` p
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = p.`package_id`
WHERE prp.`package_id` IS NULL;

/* Optional global data-quality check, not batch-scoped. */
SELECT
    COUNT(*) AS `global_invalid_distinct_facility_count`
FROM `package_route_plan`
WHERE `planned_origin_facility_id` = `planned_destination_facility_id`;

/*
  Quarantined packages were intentionally not forced into package_route_plan.
  Follow-up options for those rows include:
    - manually assign a valid distinct destination-side facility
    - create a local-P2P bypass workflow if same-origin/same-destination is legitimate
    - exclude unresolved packages from middle-mile simulation
    - delete affected packages and child records only after separate review
*/
