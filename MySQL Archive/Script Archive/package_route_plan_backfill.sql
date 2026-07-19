USE `postal_bi_system`;

/*
  Route plan backfill for packages missing package_route_plan rows.

  Why the old approach was slow:
  - It joined unresolved packages directly to every eligible facility.
  - That created a package x facility candidate set and ranked candidates per package.
  - On large backfills, that candidate explosion can become too large and cause timeouts
    or dropped connections before the final insert ever runs.

  Why this version is faster:
  - It resolves nearest facilities once per distinct ZIP5 + routing need.
  - The expensive geographic candidate build happens only between ZIP needs and
    eligible facilities, never between packages and eligible facilities.
  - All package rows that share the same ZIP need reuse the same nearest-facility result.

  Safety:
  - Only staging tables created by this script are dropped and recreated.
  - Production tables are not modified except for the final insert into package_route_plan.
  - No row-by-row loops, cursors, or per-package stored procedure calls are used.
  - No references are made to removed package_route_plan columns destination_purpose
    or route_note.
*/

SET @route_plan_backfill_started_at := CURRENT_TIMESTAMP;
SET @route_plan_backfill_inserted_count := 0;

SELECT 'PRECHECK_COUNTS' AS report_section;

SELECT
    COUNT(*) AS total_packages
FROM `package`;

SELECT
    COUNT(*) AS packages_already_in_route_plan
FROM `package_route_plan`;

SELECT
    COUNT(*) AS packages_missing_route_plan
FROM `package` p
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = p.`package_id`
WHERE prp.`package_id` IS NULL;

SELECT
    COUNT(DISTINCT LEFT(TRIM(COALESCE(rc.`zip_code`, rt.`zip_code`)), 5)) AS unique_recipient_zip5_missing_route_plan,
    COUNT(DISTINCT LEFT(TRIM(COALESCE(sc.`zip_code`, stt.`zip_code`)), 5)) AS unique_sender_zip5_missing_route_plan,
    COUNT(DISTINCT LEFT(TRIM(COALESCE(b.`zip_code`, bt.`zip_code`)), 5)) AS unique_business_zip5_missing_route_plan
FROM `package` p
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = p.`package_id`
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

SELECT
    c.`ordinal_position`,
    c.`column_name`,
    c.`column_type`,
    c.`is_nullable`,
    c.`column_default`
FROM `information_schema`.`columns` c
WHERE c.`table_schema` = DATABASE()
  AND c.`table_name` = 'package_route_plan'
ORDER BY c.`ordinal_position`;

DROP TABLE IF EXISTS `route_plan_nearest_facility_by_zip_stage`;
DROP TABLE IF EXISTS `route_plan_zip_need_stage`;
DROP TABLE IF EXISTS `route_plan_facility_geo_stage`;
DROP TABLE IF EXISTS `route_plan_first_movement_stage`;
DROP TABLE IF EXISTS `route_plan_backfill_stage`;

CREATE TABLE `route_plan_backfill_stage` (
    `package_id` binary(16) NOT NULL,
    `package_flow_type_id` int DEFAULT NULL,
    `package_flow_type_name` varchar(50) DEFAULT NULL,
    `service_type_id` int DEFAULT NULL,
    `service_type_name` varchar(50) DEFAULT NULL,
    `recipient_customer_id` binary(16) DEFAULT NULL,
    `sender_customer_id` binary(16) DEFAULT NULL,
    `sender_business_id` binary(16) DEFAULT NULL,
    `recipient_territory_id` int DEFAULT NULL,
    `sender_territory_id` int DEFAULT NULL,
    `business_territory_id` int DEFAULT NULL,
    `recipient_zip_code` varchar(10) DEFAULT NULL,
    `sender_zip_code` varchar(10) DEFAULT NULL,
    `business_zip_code` varchar(10) DEFAULT NULL,
    `recipient_zip5` char(5) DEFAULT NULL,
    `sender_zip5` char(5) DEFAULT NULL,
    `business_zip5` char(5) DEFAULT NULL,
    `recipient_preferred_facility_id` int DEFAULT NULL,
    `sender_preferred_facility_id` int DEFAULT NULL,
    `business_preferred_facility_id` int DEFAULT NULL,
    `earliest_package_movement_id` bigint DEFAULT NULL,
    `earliest_movement_event_timestamp` datetime DEFAULT NULL,
    `earliest_movement_facility_id` int DEFAULT NULL,
    `planned_origin_facility_id` int DEFAULT NULL,
    `planned_destination_facility_id` int DEFAULT NULL,
    `origin_source_label` varchar(80) DEFAULT NULL,
    `destination_source_label` varchar(80) DEFAULT NULL,
    `origin_source_code` varchar(32) DEFAULT NULL,
    `destination_source_code` varchar(32) DEFAULT NULL,
    `selection_source_compact` varchar(80) DEFAULT NULL,
    `origin_facility_type_name` varchar(50) DEFAULT NULL,
    `destination_facility_type_name` varchar(50) DEFAULT NULL,
    `origin_distance_miles` decimal(12,4) DEFAULT NULL,
    `destination_distance_miles` decimal(12,4) DEFAULT NULL,
    `locker_available_count` int DEFAULT NULL,
    `already_planned_flag` tinyint(1) NOT NULL DEFAULT 0,
    `validation_status` varchar(20) NOT NULL DEFAULT 'PENDING',
    `validation_error` varchar(120) DEFAULT NULL,
    `validation_warning` varchar(120) DEFAULT NULL,
    `created_at` timestamp NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`package_id`),
    KEY `idx_route_plan_backfill_validation` (`validation_status`),
    KEY `idx_route_plan_backfill_origin` (`planned_origin_facility_id`),
    KEY `idx_route_plan_backfill_destination` (`planned_destination_facility_id`),
    KEY `idx_route_plan_backfill_flow_type` (`package_flow_type_name`),
    KEY `idx_route_plan_backfill_service_type` (`service_type_name`),
    KEY `idx_route_plan_backfill_recipient_zip5` (`recipient_zip5`),
    KEY `idx_route_plan_backfill_sender_zip5` (`sender_zip5`),
    KEY `idx_route_plan_backfill_business_zip5` (`business_zip5`)
) ENGINE=InnoDB;

INSERT INTO `route_plan_backfill_stage` (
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
    `recipient_zip_code`,
    `sender_zip_code`,
    `business_zip_code`,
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
    COALESCE(rc.`zip_code`, rt.`zip_code`) AS `recipient_zip_code`,
    COALESCE(sc.`zip_code`, stt.`zip_code`) AS `sender_zip_code`,
    COALESCE(b.`zip_code`, bt.`zip_code`) AS `business_zip_code`,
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

CREATE TABLE `route_plan_first_movement_stage` (
    `package_id` binary(16) NOT NULL,
    `package_movement_id` bigint NOT NULL,
    `event_timestamp` datetime NOT NULL,
    `facility_id` int DEFAULT NULL,
    PRIMARY KEY (`package_id`),
    KEY `idx_route_plan_first_movement_facility` (`facility_id`)
) ENGINE=InnoDB;

INSERT INTO `route_plan_first_movement_stage` (
    `package_id`,
    `package_movement_id`,
    `event_timestamp`,
    `facility_id`
)
SELECT
    ranked.`package_id`,
    ranked.`package_movement_id`,
    ranked.`event_timestamp`,
    ranked.`facility_id`
FROM (
    SELECT
        pm.`package_id`,
        pm.`package_movement_id`,
        pm.`event_timestamp`,
        pm.`facility_id`,
        ROW_NUMBER() OVER (
            PARTITION BY pm.`package_id`
            ORDER BY pm.`event_timestamp` ASC, pm.`package_movement_id` ASC
        ) AS `rn`
    FROM `package_movement` pm
    INNER JOIN `route_plan_backfill_stage` s
        ON s.`package_id` = pm.`package_id`
) ranked
WHERE ranked.`rn` = 1;

UPDATE `route_plan_backfill_stage` s
INNER JOIN `route_plan_first_movement_stage` fm
    ON fm.`package_id` = s.`package_id`
SET
    s.`earliest_package_movement_id` = fm.`package_movement_id`,
    s.`earliest_movement_event_timestamp` = fm.`event_timestamp`,
    s.`earliest_movement_facility_id` = fm.`facility_id`,
    s.`planned_origin_facility_id` = fm.`facility_id`,
    s.`origin_source_label` = 'EARLIEST_MOVEMENT_AUTHORITATIVE',
    s.`origin_source_code` = 'EARLY_MOVE'
WHERE fm.`facility_id` IS NOT NULL;

UPDATE `route_plan_backfill_stage` s
INNER JOIN `facility` f
    ON f.`facility_id` = s.`business_preferred_facility_id`
INNER JOIN `facility_type` ft
    ON ft.`facility_type_id` = f.`facility_type_id`
SET
    s.`planned_origin_facility_id` = s.`business_preferred_facility_id`,
    s.`origin_source_label` = 'B2C_BUSINESS_PREFERRED_MAIL_PROCESSING',
    s.`origin_source_code` = 'B2C_PREF_MP'
WHERE s.`package_flow_type_name` = 'B2C'
  AND s.`planned_origin_facility_id` IS NULL
  AND ft.`facility_type_name` = 'Mail Processing';

UPDATE `route_plan_backfill_stage` s
INNER JOIN `facility` f
    ON f.`facility_id` = s.`sender_preferred_facility_id`
INNER JOIN `facility_type` ft
    ON ft.`facility_type_id` = f.`facility_type_id`
SET
    s.`planned_origin_facility_id` = s.`sender_preferred_facility_id`,
    s.`origin_source_label` = 'P2P_SENDER_PREFERRED_POST_OFFICE',
    s.`origin_source_code` = 'P2P_PREF_PO'
WHERE s.`package_flow_type_name` = 'P2P'
  AND s.`planned_origin_facility_id` IS NULL
  AND ft.`facility_type_name` = 'Post Office';

UPDATE `route_plan_backfill_stage` s
INNER JOIN `facility` f
    ON f.`facility_id` = s.`recipient_preferred_facility_id`
INNER JOIN `facility_type` ft
    ON ft.`facility_type_id` = f.`facility_type_id`
SET
    s.`planned_destination_facility_id` = s.`recipient_preferred_facility_id`,
    s.`destination_source_label` = 'RECIPIENT_PREFERRED_POST_OFFICE',
    s.`destination_source_code` = 'RECIP_PREF_PO'
WHERE s.`service_type_name` IN ('Delivery', 'Pickup')
  AND s.`planned_destination_facility_id` IS NULL
  AND ft.`facility_type_name` = 'Post Office';

CREATE TABLE `route_plan_facility_geo_stage` (
    `facility_id` int NOT NULL,
    `facility_type_name` varchar(50) NOT NULL,
    `facility_zip5` char(5) NOT NULL,
    `latitude` decimal(10,6) NOT NULL,
    `longitude` decimal(10,6) NOT NULL,
    `locker_available_count` int NOT NULL DEFAULT 0,
    `locker_total_count` int NOT NULL DEFAULT 0,
    `locker_capable_flag` tinyint(1) NOT NULL DEFAULT 0,
    PRIMARY KEY (`facility_id`),
    KEY `idx_route_plan_facility_geo_type_zip` (`facility_type_name`, `facility_zip5`),
    KEY `idx_route_plan_facility_geo_locker_capable` (`locker_capable_flag`, `facility_zip5`)
) ENGINE=InnoDB;

INSERT INTO `route_plan_facility_geo_stage` (
    `facility_id`,
    `facility_type_name`,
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
INNER JOIN `facility_type` ft
    ON ft.`facility_type_id` = f.`facility_type_id`
INNER JOIN `zip_geo` zg
    ON zg.`zip_code` = LEFT(TRIM(f.`zip_code`), 5)
LEFT JOIN (
    SELECT
        ll.`facility_id`,
        SUM(CASE WHEN sl.`locker_status` = 'Available' THEN 1 ELSE 0 END) AS `locker_available_count`,
        COUNT(*) AS `locker_total_count`
    FROM `lockerlocations` ll
    INNER JOIN `smartlocker` sl
        ON sl.`locker_location_id` = ll.`locker_location_id`
    GROUP BY ll.`facility_id`
) lockers
    ON lockers.`facility_id` = f.`facility_id`
WHERE ft.`facility_type_name` IN ('Post Office', 'Mail Processing')
   OR COALESCE(lockers.`locker_total_count`, 0) > 0;

UPDATE `route_plan_backfill_stage` s
INNER JOIN `route_plan_facility_geo_stage` fg
    ON fg.`facility_id` = s.`recipient_preferred_facility_id`
SET
    s.`planned_destination_facility_id` = s.`recipient_preferred_facility_id`,
    s.`destination_source_label` = 'SMARTLOCKER_PREFERRED_LOCKER_CAPABLE_FACILITY',
    s.`destination_source_code` = 'SL_PREF_LOCKER',
    s.`locker_available_count` = fg.`locker_available_count`
WHERE s.`service_type_name` = 'SmartLocker'
  AND s.`planned_destination_facility_id` IS NULL
  AND fg.`locker_capable_flag` = 1
  AND fg.`locker_available_count` > 0;

CREATE TABLE `route_plan_zip_need_stage` (
    `need_code` varchar(24) NOT NULL,
    `zip5` char(5) NOT NULL,
    `latitude` decimal(10,6) NOT NULL,
    `longitude` decimal(10,6) NOT NULL,
    PRIMARY KEY (`need_code`, `zip5`),
    KEY `idx_route_plan_zip_need_code` (`need_code`)
) ENGINE=InnoDB;

INSERT INTO `route_plan_zip_need_stage` (
    `need_code`,
    `zip5`,
    `latitude`,
    `longitude`
)
SELECT DISTINCT
    'B2C_NEAR_MP' AS `need_code`,
    s.`business_zip5`,
    zg.`latitude`,
    zg.`longitude`
FROM `route_plan_backfill_stage` s
INNER JOIN `zip_geo` zg
    ON zg.`zip_code` = s.`business_zip5`
WHERE s.`package_flow_type_name` = 'B2C'
  AND s.`planned_origin_facility_id` IS NULL
  AND s.`business_zip5` IS NOT NULL;

INSERT INTO `route_plan_zip_need_stage` (
    `need_code`,
    `zip5`,
    `latitude`,
    `longitude`
)
SELECT DISTINCT
    'P2P_NEAR_PO' AS `need_code`,
    s.`sender_zip5`,
    zg.`latitude`,
    zg.`longitude`
FROM `route_plan_backfill_stage` s
INNER JOIN `zip_geo` zg
    ON zg.`zip_code` = s.`sender_zip5`
WHERE s.`package_flow_type_name` = 'P2P'
  AND s.`planned_origin_facility_id` IS NULL
  AND s.`sender_zip5` IS NOT NULL;

INSERT INTO `route_plan_zip_need_stage` (
    `need_code`,
    `zip5`,
    `latitude`,
    `longitude`
)
SELECT DISTINCT
    'RECIP_NEAR_PO' AS `need_code`,
    s.`recipient_zip5`,
    zg.`latitude`,
    zg.`longitude`
FROM `route_plan_backfill_stage` s
INNER JOIN `zip_geo` zg
    ON zg.`zip_code` = s.`recipient_zip5`
WHERE s.`planned_destination_facility_id` IS NULL
  AND s.`recipient_zip5` IS NOT NULL
  AND s.`service_type_name` IN ('Delivery', 'Pickup', 'SmartLocker');

INSERT INTO `route_plan_zip_need_stage` (
    `need_code`,
    `zip5`,
    `latitude`,
    `longitude`
)
SELECT DISTINCT
    'RECIP_NEAR_LOCKER' AS `need_code`,
    s.`recipient_zip5`,
    zg.`latitude`,
    zg.`longitude`
FROM `route_plan_backfill_stage` s
INNER JOIN `zip_geo` zg
    ON zg.`zip_code` = s.`recipient_zip5`
WHERE s.`planned_destination_facility_id` IS NULL
  AND s.`recipient_zip5` IS NOT NULL
  AND s.`service_type_name` = 'SmartLocker'
  AND EXISTS (
      SELECT 1
      FROM `route_plan_facility_geo_stage` fg
      WHERE fg.`locker_capable_flag` = 1
        AND fg.`locker_available_count` > 0
  );

CREATE TABLE `route_plan_nearest_facility_by_zip_stage` (
    `need_code` varchar(24) NOT NULL,
    `zip5` char(5) NOT NULL,
    `facility_id` int NOT NULL,
    `facility_type_name` varchar(50) NOT NULL,
    `distance_miles` decimal(12,4) NOT NULL,
    `locker_available_count` int NOT NULL DEFAULT 0,
    `candidate_rank` int NOT NULL,
    PRIMARY KEY (`need_code`, `zip5`, `candidate_rank`),
    KEY `idx_route_plan_nearest_facility_id` (`facility_id`)
) ENGINE=InnoDB;

INSERT INTO `route_plan_nearest_facility_by_zip_stage` (
    `need_code`,
    `zip5`,
    `facility_id`,
    `facility_type_name`,
    `distance_miles`,
    `locker_available_count`,
    `candidate_rank`
)
SELECT
    ranked.`need_code`,
    ranked.`zip5`,
    ranked.`facility_id`,
    ranked.`facility_type_name`,
    ranked.`distance_miles`,
    ranked.`locker_available_count`,
    ranked.`candidate_rank`
FROM (
    SELECT
        zn.`need_code`,
        zn.`zip5`,
        fg.`facility_id`,
        fg.`facility_type_name`,
        3959 * ACOS(
            LEAST(
                1,
                GREATEST(
                    -1,
                    COS(RADIANS(zn.`latitude`)) * COS(RADIANS(fg.`latitude`))
                    * COS(RADIANS(fg.`longitude`) - RADIANS(zn.`longitude`))
                    + SIN(RADIANS(zn.`latitude`)) * SIN(RADIANS(fg.`latitude`))
                )
            )
        ) AS `distance_miles`,
        fg.`locker_available_count`,
        ROW_NUMBER() OVER (
            PARTITION BY zn.`need_code`, zn.`zip5`
            ORDER BY
                3959 * ACOS(
                    LEAST(
                        1,
                        GREATEST(
                            -1,
                            COS(RADIANS(zn.`latitude`)) * COS(RADIANS(fg.`latitude`))
                            * COS(RADIANS(fg.`longitude`) - RADIANS(zn.`longitude`))
                            + SIN(RADIANS(zn.`latitude`)) * SIN(RADIANS(fg.`latitude`))
                        )
                    )
                ) ASC,
                fg.`facility_id` ASC
        ) AS `candidate_rank`
    FROM `route_plan_zip_need_stage` zn
    INNER JOIN `route_plan_facility_geo_stage` fg
        ON (
            zn.`need_code` = 'B2C_NEAR_MP'
            AND fg.`facility_type_name` = 'Mail Processing'
        ) OR (
            zn.`need_code` IN ('P2P_NEAR_PO', 'RECIP_NEAR_PO')
            AND fg.`facility_type_name` = 'Post Office'
        ) OR (
            zn.`need_code` = 'RECIP_NEAR_LOCKER'
            AND fg.`locker_capable_flag` = 1
            AND fg.`locker_available_count` > 0
        )
) ranked
WHERE ranked.`candidate_rank` = 1;

UPDATE `route_plan_backfill_stage` s
INNER JOIN `route_plan_nearest_facility_by_zip_stage` nz
    ON nz.`need_code` = 'B2C_NEAR_MP'
   AND nz.`zip5` = s.`business_zip5`
   AND nz.`candidate_rank` = 1
SET
    s.`planned_origin_facility_id` = nz.`facility_id`,
    s.`origin_source_label` = 'B2C_NEAREST_MAIL_PROCESSING',
    s.`origin_source_code` = 'B2C_NEAR_MP',
    s.`origin_distance_miles` = nz.`distance_miles`
WHERE s.`package_flow_type_name` = 'B2C'
  AND s.`planned_origin_facility_id` IS NULL;

UPDATE `route_plan_backfill_stage` s
INNER JOIN `route_plan_nearest_facility_by_zip_stage` nz
    ON nz.`need_code` = 'P2P_NEAR_PO'
   AND nz.`zip5` = s.`sender_zip5`
   AND nz.`candidate_rank` = 1
SET
    s.`planned_origin_facility_id` = nz.`facility_id`,
    s.`origin_source_label` = 'P2P_NEAREST_POST_OFFICE',
    s.`origin_source_code` = 'P2P_NEAR_PO',
    s.`origin_distance_miles` = nz.`distance_miles`
WHERE s.`package_flow_type_name` = 'P2P'
  AND s.`planned_origin_facility_id` IS NULL;

UPDATE `route_plan_backfill_stage` s
INNER JOIN `route_plan_nearest_facility_by_zip_stage` nz
    ON nz.`need_code` = 'RECIP_NEAR_PO'
   AND nz.`zip5` = s.`recipient_zip5`
   AND nz.`candidate_rank` = 1
SET
    s.`planned_destination_facility_id` = nz.`facility_id`,
    s.`destination_source_label` = 'RECIPIENT_NEAREST_POST_OFFICE',
    s.`destination_source_code` = 'RECIP_NEAR_PO',
    s.`destination_distance_miles` = nz.`distance_miles`
WHERE s.`planned_destination_facility_id` IS NULL
  AND s.`service_type_name` IN ('Delivery', 'Pickup');

UPDATE `route_plan_backfill_stage` s
INNER JOIN `route_plan_nearest_facility_by_zip_stage` nz
    ON nz.`need_code` = 'RECIP_NEAR_LOCKER'
   AND nz.`zip5` = s.`recipient_zip5`
   AND nz.`candidate_rank` = 1
SET
    s.`planned_destination_facility_id` = nz.`facility_id`,
    s.`destination_source_label` = 'SMARTLOCKER_NEAREST_LOCKER_CAPABLE_FACILITY',
    s.`destination_source_code` = 'SL_NEAR_LOCKER',
    s.`destination_distance_miles` = nz.`distance_miles`,
    s.`locker_available_count` = nz.`locker_available_count`
WHERE s.`service_type_name` = 'SmartLocker'
  AND s.`planned_destination_facility_id` IS NULL;

UPDATE `route_plan_backfill_stage` s
INNER JOIN `route_plan_nearest_facility_by_zip_stage` nz
    ON nz.`need_code` = 'RECIP_NEAR_PO'
   AND nz.`zip5` = s.`recipient_zip5`
   AND nz.`candidate_rank` = 1
SET
    s.`planned_destination_facility_id` = nz.`facility_id`,
    s.`destination_source_label` = 'SMARTLOCKER_FALLBACK_POST_OFFICE',
    s.`destination_source_code` = 'SL_FALLBACK_PO',
    s.`destination_distance_miles` = nz.`distance_miles`
WHERE s.`service_type_name` = 'SmartLocker'
  AND s.`planned_destination_facility_id` IS NULL;

UPDATE `route_plan_backfill_stage` s
LEFT JOIN `facility` fo
    ON fo.`facility_id` = s.`planned_origin_facility_id`
LEFT JOIN `facility_type` fto
    ON fto.`facility_type_id` = fo.`facility_type_id`
LEFT JOIN `facility` fd
    ON fd.`facility_id` = s.`planned_destination_facility_id`
LEFT JOIN `facility_type` ftd
    ON ftd.`facility_type_id` = fd.`facility_type_id`
SET
    s.`origin_facility_type_name` = fto.`facility_type_name`,
    s.`destination_facility_type_name` = ftd.`facility_type_name`,
    s.`selection_source_compact` = LEFT(
        CONCAT(
            'BF|',
            COALESCE(s.`origin_source_code`, 'NO_ORIGIN'),
            '|',
            COALESCE(s.`destination_source_code`, 'NO_DEST')
        ),
        80
    );

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_status` = 'INVALID',
    s.`validation_error` = 'PACKAGE_ALREADY_PLANNED',
    s.`already_planned_flag` = 1
WHERE EXISTS (
    SELECT 1
    FROM `package_route_plan` prp
    WHERE prp.`package_id` = s.`package_id`
);

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_status` = 'INVALID',
    s.`validation_error` = 'PACKAGE_MISSING'
WHERE s.`validation_status` = 'PENDING'
  AND NOT EXISTS (
      SELECT 1
      FROM `package` p
      WHERE p.`package_id` = s.`package_id`
  );

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_status` = 'INVALID',
    s.`validation_error` = 'ORIGIN_NULL'
WHERE s.`validation_status` = 'PENDING'
  AND s.`planned_origin_facility_id` IS NULL;

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_status` = 'INVALID',
    s.`validation_error` = 'DESTINATION_NULL'
WHERE s.`validation_status` = 'PENDING'
  AND s.`planned_destination_facility_id` IS NULL;

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_status` = 'INVALID',
    s.`validation_error` = 'ORIGIN_FACILITY_MISSING'
WHERE s.`validation_status` = 'PENDING'
  AND NOT EXISTS (
      SELECT 1
      FROM `facility` f
      WHERE f.`facility_id` = s.`planned_origin_facility_id`
  );

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_status` = 'INVALID',
    s.`validation_error` = 'DESTINATION_FACILITY_MISSING'
WHERE s.`validation_status` = 'PENDING'
  AND NOT EXISTS (
      SELECT 1
      FROM `facility` f
      WHERE f.`facility_id` = s.`planned_destination_facility_id`
  );

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_status` = 'INVALID',
    s.`validation_error` = 'B2C_FALLBACK_ORIGIN_NOT_MAIL_PROCESSING'
WHERE s.`validation_status` = 'PENDING'
  AND s.`package_flow_type_name` = 'B2C'
  AND s.`origin_source_label` <> 'EARLIEST_MOVEMENT_AUTHORITATIVE'
  AND COALESCE(s.`origin_facility_type_name`, '') <> 'Mail Processing';

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_status` = 'INVALID',
    s.`validation_error` = 'P2P_FALLBACK_ORIGIN_NOT_POST_OFFICE'
WHERE s.`validation_status` = 'PENDING'
  AND s.`package_flow_type_name` = 'P2P'
  AND s.`origin_source_label` <> 'EARLIEST_MOVEMENT_AUTHORITATIVE'
  AND COALESCE(s.`origin_facility_type_name`, '') <> 'Post Office';

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_status` = 'INVALID',
    s.`validation_error` = 'DELIVERY_PICKUP_DESTINATION_NOT_POST_OFFICE'
WHERE s.`validation_status` = 'PENDING'
  AND s.`service_type_name` IN ('Delivery', 'Pickup')
  AND COALESCE(s.`destination_facility_type_name`, '') <> 'Post Office';

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_warning` = 'ORIGIN_EQUALS_DESTINATION'
WHERE s.`planned_origin_facility_id` IS NOT NULL
  AND s.`planned_origin_facility_id` = s.`planned_destination_facility_id`;

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_status` = 'INVALID',
    s.`validation_error` = 'ORIGIN_EQUALS_DESTINATION'
WHERE s.`validation_status` = 'PENDING'
  AND s.`planned_origin_facility_id` IS NOT NULL
  AND s.`planned_origin_facility_id` = s.`planned_destination_facility_id`;

UPDATE `route_plan_backfill_stage` s
SET
    s.`validation_status` = 'VALID',
    s.`validation_error` = NULL
WHERE s.`validation_status` = 'PENDING';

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
    s.`planned_origin_facility_id`,
    s.`planned_destination_facility_id`,
    LEFT(COALESCE(s.`selection_source_compact`, 'BF|UNRESOLVED'), 80) AS `selection_source`,
    @route_plan_backfill_started_at AS `selected_at`
FROM `route_plan_backfill_stage` s
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = s.`package_id`
WHERE s.`validation_status` = 'VALID'
  AND prp.`package_id` IS NULL;

SET @route_plan_backfill_inserted_count := ROW_COUNT();

COMMIT;

SELECT 'FINAL_REPORTS' AS report_section;

SELECT
    COUNT(*) AS staged_packages
FROM `route_plan_backfill_stage`;

SELECT
    COUNT(*) AS valid_staged_rows
FROM `route_plan_backfill_stage`
WHERE `validation_status` = 'VALID';

SELECT
    COUNT(*) AS invalid_staged_rows
FROM `route_plan_backfill_stage`
WHERE `validation_status` = 'INVALID';

SELECT
    `validation_error`,
    COUNT(*) AS invalid_rows
FROM `route_plan_backfill_stage`
WHERE `validation_status` = 'INVALID'
GROUP BY `validation_error`
ORDER BY invalid_rows DESC, `validation_error`;

SELECT
    @route_plan_backfill_inserted_count AS inserted_count;

SELECT
    COUNT(*) AS remaining_packages_without_route_plans
FROM `package` p
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = p.`package_id`
WHERE prp.`package_id` IS NULL;

SELECT
    COUNT(*) AS distinct_zip_needs_generated
FROM `route_plan_zip_need_stage`;

SELECT
    COUNT(*) AS nearest_facility_zip_rows_generated
FROM `route_plan_nearest_facility_by_zip_stage`;

SELECT
    COUNT(*) AS staged_packages,
    (SELECT COUNT(*) FROM `route_plan_zip_need_stage`) AS zip_need_rows,
    (SELECT COUNT(*) FROM `route_plan_nearest_facility_by_zip_stage`) AS nearest_zip_rows
FROM `route_plan_backfill_stage`;

SELECT
    HEX(s.`package_id`) AS `package_id_hex`,
    s.`package_flow_type_name`,
    s.`service_type_name`,
    s.`recipient_zip5`,
    s.`sender_zip5`,
    s.`business_zip5`,
    s.`origin_source_label`,
    s.`destination_source_label`,
    s.`planned_origin_facility_id`,
    s.`planned_destination_facility_id`,
    s.`origin_facility_type_name`,
    s.`destination_facility_type_name`,
    s.`validation_warning`,
    s.`validation_error`
FROM `route_plan_backfill_stage` s
WHERE s.`validation_status` = 'INVALID'
ORDER BY s.`validation_error`, HEX(s.`package_id`)
LIMIT 50;
