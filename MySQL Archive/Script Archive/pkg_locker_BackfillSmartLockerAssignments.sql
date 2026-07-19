USE `postal_bi_system`;

/*
  pkg_locker_BackfillSmartLockerAssignments.sql

  Repair/refactor scope:
    - preserve the existing SmartLocker assignment backfill intent
    - preserve the procedure name and parameters
    - fix correctness, idempotency, and batch performance
    - keep scope limited to SmartLocker lockerassignment/package_to_locker backfill
*/

CREATE TABLE IF NOT EXISTS `stage_pkg_locker_backfill_run` (
    `run_id` CHAR(36) NOT NULL,
    `started_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `completed_at` DATETIME DEFAULT NULL,
    `batch_size` INT NOT NULL,
    `dry_run_flag` TINYINT(1) NOT NULL,
    `keep_stage_flag` TINYINT(1) NOT NULL,
    `procedure_status` VARCHAR(20) NOT NULL DEFAULT 'STARTED',
    `candidate_count` INT NOT NULL DEFAULT 0,
    `match_count` INT NOT NULL DEFAULT 0,
    `lockerassignment_inserted_count` INT NOT NULL DEFAULT 0,
    `package_to_locker_inserted_count` INT NOT NULL DEFAULT 0,
    `message` VARCHAR(255) DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`),
    KEY `idx_stage_pkg_locker_backfill_run_status` (`procedure_status`, `started_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `stage_pkg_locker_backfill_batch` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `received_date` DATETIME NOT NULL,
    `recipient_customer_id` BINARY(16) NOT NULL,
    `recipient_territory_id` INT DEFAULT NULL,
    `recipient_zip5` CHAR(5) DEFAULT NULL,
    `recipient_city` VARCHAR(50) DEFAULT NULL,
    `recipient_state_code` CHAR(2) DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`),
    KEY `idx_stage_pkg_locker_backfill_batch_pkg` (`package_id`),
    KEY `idx_stage_pkg_locker_backfill_batch_order` (`run_id`, `received_date`, `package_id`),
    KEY `idx_stage_pkg_locker_backfill_batch_geo` (`run_id`, `recipient_territory_id`, `recipient_zip5`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `stage_pkg_locker_backfill_movement` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `placed_at` DATETIME DEFAULT NULL,
    `placed_facility_id` INT DEFAULT NULL,
    `assigned_at` DATETIME DEFAULT NULL,
    `assigned_facility_id` INT DEFAULT NULL,
    `retrieved_at` DATETIME DEFAULT NULL,
    `retrieved_facility_id` INT DEFAULT NULL,
    `latest_final_mile_at` DATETIME DEFAULT NULL,
    `latest_final_mile_facility_id` INT DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`),
    KEY `idx_stage_pkg_locker_backfill_movement_pkg` (`package_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `stage_pkg_locker_backfill_geo_request` (
    `run_id` CHAR(36) NOT NULL,
    `geo_key` VARCHAR(64) NOT NULL,
    `recipient_territory_id` INT DEFAULT NULL,
    `recipient_zip5` CHAR(5) DEFAULT NULL,
    `recipient_city` VARCHAR(50) DEFAULT NULL,
    `recipient_state_code` CHAR(2) DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `geo_key`),
    KEY `idx_stage_pkg_locker_backfill_geo_request_zip` (`run_id`, `recipient_zip5`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `stage_pkg_locker_backfill_geo_resolve` (
    `run_id` CHAR(36) NOT NULL,
    `geo_key` VARCHAR(64) NOT NULL,
    `fallback_facility_id` INT DEFAULT NULL,
    `fallback_locker_location_id` INT DEFAULT NULL,
    `distance_meters` DECIMAL(18,2) DEFAULT NULL,
    `resolution_source` VARCHAR(80) DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `geo_key`),
    KEY `idx_stage_pkg_locker_backfill_geo_resolve_location` (`run_id`, `fallback_locker_location_id`, `fallback_facility_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `stage_pkg_locker_backfill_candidate` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `recipient_customer_id` BINARY(16) NOT NULL,
    `service_type_name` VARCHAR(30) NOT NULL,
    `current_status_name` VARCHAR(30) NOT NULL,
    `route_plan_destination_facility_id` INT DEFAULT NULL,
    `placed_facility_id` INT DEFAULT NULL,
    `assigned_facility_id` INT DEFAULT NULL,
    `latest_final_mile_facility_id` INT DEFAULT NULL,
    `resolved_destination_facility_id` INT DEFAULT NULL,
    `resolved_destination_source` VARCHAR(80) DEFAULT NULL,
    `locker_location_id` INT DEFAULT NULL,
    `assignment_anchor_at` DATETIME DEFAULT NULL,
    `expires_at` DATETIME DEFAULT NULL,
    `retrieved_at` DATETIME DEFAULT NULL,
    `active_assignment_flag` TINYINT(1) NOT NULL DEFAULT 0,
    `exclusion_code` VARCHAR(80) DEFAULT NULL,
    `exclusion_detail` VARCHAR(255) DEFAULT NULL,
    `unresolved_code` VARCHAR(80) DEFAULT NULL,
    `unresolved_detail` VARCHAR(255) DEFAULT NULL,
    `matched_locker_id` INT DEFAULT NULL,
    `match_phase` VARCHAR(20) DEFAULT NULL,
    `selected_assignment_id` INT DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`),
    KEY `idx_stage_pkg_locker_backfill_candidate_location` (`run_id`, `locker_location_id`, `assignment_anchor_at`, `package_id`),
    KEY `idx_stage_pkg_locker_backfill_candidate_state` (`run_id`, `unresolved_code`, `exclusion_code`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `stage_pkg_locker_backfill_locker_pool` (
    `run_id` CHAR(36) NOT NULL,
    `locker_location_id` INT NOT NULL,
    `locker_id` INT NOT NULL,
    `locker_status` VARCHAR(30) NOT NULL,
    `has_active_assignment` TINYINT(1) NOT NULL DEFAULT 0,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `locker_id`),
    KEY `idx_stage_pkg_locker_backfill_locker_pool_location` (`run_id`, `locker_location_id`, `locker_status`, `locker_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `stage_pkg_locker_backfill_match` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `recipient_customer_id` BINARY(16) NOT NULL,
    `locker_location_id` INT NOT NULL,
    `locker_id` INT NOT NULL,
    `assigned_at` DATETIME NOT NULL,
    `expires_at` DATETIME NOT NULL,
    `retrieved_at` DATETIME DEFAULT NULL,
    `active_assignment_flag` TINYINT(1) NOT NULL DEFAULT 0,
    `match_phase` VARCHAR(20) NOT NULL,
    `signature_rank` INT DEFAULT NULL,
    `selected_assignment_id` INT DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`),
    KEY `idx_stage_pkg_locker_backfill_match_locker` (`run_id`, `locker_id`, `assigned_at`, `package_id`),
    KEY `idx_stage_pkg_locker_backfill_match_signature` (`run_id`, `locker_id`, `recipient_customer_id`, `assigned_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `stage_pkg_locker_backfill_assignment_existing` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `locker_assignment_id` INT NOT NULL,
    `assignment_rank` INT NOT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`),
    KEY `idx_stage_pkg_locker_backfill_assignment_existing_assignment` (`run_id`, `locker_assignment_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `stage_pkg_locker_backfill_insert_queue` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `existing_signature_count` INT NOT NULL DEFAULT 0,
    `insert_rank` INT NOT NULL,
    `locker_assignment_id` INT DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`),
    KEY `idx_stage_pkg_locker_backfill_insert_queue_assignment` (`run_id`, `locker_assignment_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

DELIMITER $$

DROP PROCEDURE IF EXISTS `pkg_locker_BackfillSmartLockerAssignments` $$
CREATE PROCEDURE `pkg_locker_BackfillSmartLockerAssignments`(
    IN `p_batch_size` INT,
    IN `p_dry_run` TINYINT,
    IN `p_keep_stage` TINYINT
)
proc_main: BEGIN
    DECLARE v_run_id CHAR(36) DEFAULT UUID();
    DECLARE v_batch_size INT DEFAULT 1000;
    DECLARE v_dry_run TINYINT(1) DEFAULT 1;
    DECLARE v_keep_stage TINYINT(1) DEFAULT 0;
    DECLARE v_batch_candidate_count INT DEFAULT 0;
    DECLARE v_match_count INT DEFAULT 0;
    DECLARE v_inserted_lockerassignment_count INT DEFAULT 0;
    DECLARE v_inserted_package_to_locker_count INT DEFAULT 0;
    DECLARE v_unmatched_assignment_count INT DEFAULT 0;
    DECLARE v_missing_package_link_count INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        UPDATE `stage_pkg_locker_backfill_run`
        SET `completed_at` = CURRENT_TIMESTAMP,
            `procedure_status` = 'FAILED',
            `message` = 'Backfill aborted due to SQL exception.'
        WHERE `run_id` = v_run_id;
        RESIGNAL;
    END;

    SET v_batch_size = CASE
        WHEN COALESCE(p_batch_size, 0) <= 0 THEN 1000
        ELSE p_batch_size
    END;
    SET v_dry_run = CASE WHEN COALESCE(p_dry_run, 1) <> 0 THEN 1 ELSE 0 END;
    SET v_keep_stage = CASE WHEN COALESCE(p_keep_stage, 0) <> 0 THEN 1 ELSE 0 END;

    IF NOT EXISTS (
        SELECT 1
        FROM `information_schema`.`columns`
        WHERE `table_schema` = DATABASE()
          AND `table_name` = 'incident_type'
          AND `column_name` = 'type_name'
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'incident_type.type_name is required by pkg_locker_BackfillSmartLockerAssignments.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM `service_type`
        WHERE `service_type_name` = 'SmartLocker'
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'service_type SmartLocker row is required.';
    END IF;

    INSERT INTO `stage_pkg_locker_backfill_run` (
        `run_id`,
        `batch_size`,
        `dry_run_flag`,
        `keep_stage_flag`,
        `message`
    )
    VALUES (
        v_run_id,
        v_batch_size,
        v_dry_run,
        v_keep_stage,
        'Run initialized.'
    );

    /*
      1. True processing batch first.
         Only unlinked SmartLocker packages consume the batch limit.
    */
    INSERT INTO `stage_pkg_locker_backfill_batch` (
        `run_id`,
        `package_id`,
        `received_date`,
        `recipient_customer_id`,
        `recipient_territory_id`,
        `recipient_zip5`,
        `recipient_city`,
        `recipient_state_code`
    )
    SELECT
        v_run_id,
        p.`package_id`,
        p.`received_date`,
        p.`recipient_customer_id`,
        COALESCE(sd.`recipient_territory_id`, c.`territory_id`),
        LEFT(TRIM(c.`zip_code`), 5),
        c.`city`,
        c.`state_code`
    FROM `package` p
    JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    JOIN `customer` c
        ON c.`customer_id` = p.`recipient_customer_id`
    LEFT JOIN `shippingdetails` sd
        ON sd.`package_id` = p.`package_id`
    LEFT JOIN `package_to_locker` ptl
        ON ptl.`package_id` = p.`package_id`
    WHERE st.`service_type_name` = 'SmartLocker'
      AND ptl.`package_id` IS NULL
    ORDER BY p.`received_date`, p.`package_id`
    LIMIT v_batch_size;

    SET v_batch_candidate_count = ROW_COUNT();

    /*
      2. Exact movement facts for only the staged batch.
         Timestamp/facility pairs always come from the same ranked row.
    */
    INSERT INTO `stage_pkg_locker_backfill_movement` (
        `run_id`,
        `package_id`,
        `placed_at`,
        `placed_facility_id`,
        `assigned_at`,
        `assigned_facility_id`,
        `retrieved_at`,
        `retrieved_facility_id`,
        `latest_final_mile_at`,
        `latest_final_mile_facility_id`
    )
    WITH
    placed_ranked AS (
        SELECT
            b.`run_id`,
            pm.`package_id`,
            pm.`event_timestamp`,
            COALESCE(pm.`facility_id`, pm.`to_facility_id`, pm.`from_facility_id`) AS facility_id,
            ROW_NUMBER() OVER (
                PARTITION BY pm.`package_id`
                ORDER BY pm.`event_timestamp` DESC, pm.`package_movement_id` DESC
            ) AS rn
        FROM `stage_pkg_locker_backfill_batch` b
        JOIN `package_movement` pm
            ON pm.`package_id` = b.`package_id`
        LEFT JOIN `package_movement_event_type` pmet
            ON pmet.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
        LEFT JOIN `package_status` ps
            ON ps.`package_status_id` = pm.`package_status_id`
        WHERE b.`run_id` = v_run_id
          AND (
                pmet.`event_type_name` = 'Placed In SmartLocker'
             OR ps.`status_name` = 'Placed In SmartLocker'
          )
    ),
    assigned_ranked AS (
        SELECT
            b.`run_id`,
            pm.`package_id`,
            pm.`event_timestamp`,
            COALESCE(pm.`facility_id`, pm.`to_facility_id`, pm.`from_facility_id`) AS facility_id,
            ROW_NUMBER() OVER (
                PARTITION BY pm.`package_id`
                ORDER BY pm.`event_timestamp` DESC, pm.`package_movement_id` DESC
            ) AS rn
        FROM `stage_pkg_locker_backfill_batch` b
        JOIN `package_movement` pm
            ON pm.`package_id` = b.`package_id`
        LEFT JOIN `package_status` ps
            ON ps.`package_status_id` = pm.`package_status_id`
        WHERE b.`run_id` = v_run_id
          AND ps.`status_name` = 'Assigned To SmartLocker'
    ),
    retrieved_ranked AS (
        SELECT
            b.`run_id`,
            pm.`package_id`,
            pm.`event_timestamp`,
            COALESCE(pm.`facility_id`, pm.`to_facility_id`, pm.`from_facility_id`) AS facility_id,
            ROW_NUMBER() OVER (
                PARTITION BY pm.`package_id`
                ORDER BY pm.`event_timestamp` DESC, pm.`package_movement_id` DESC
            ) AS rn
        FROM `stage_pkg_locker_backfill_batch` b
        JOIN `package_movement` pm
            ON pm.`package_id` = b.`package_id`
        LEFT JOIN `package_movement_event_type` pmet
            ON pmet.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
        LEFT JOIN `package_status` ps
            ON ps.`package_status_id` = pm.`package_status_id`
        WHERE b.`run_id` = v_run_id
          AND (
                pmet.`event_type_name` = 'Retrieved From SmartLocker'
             OR ps.`status_name` = 'SmartLocker Pickup Completed'
          )
    ),
    final_mile_ranked AS (
        SELECT
            b.`run_id`,
            pm.`package_id`,
            pm.`event_timestamp`,
            COALESCE(pm.`to_facility_id`, pm.`facility_id`, pm.`from_facility_id`) AS facility_id,
            ROW_NUMBER() OVER (
                PARTITION BY pm.`package_id`
                ORDER BY pm.`event_timestamp` DESC, pm.`package_movement_id` DESC
            ) AS rn
        FROM `stage_pkg_locker_backfill_batch` b
        JOIN `package_movement` pm
            ON pm.`package_id` = b.`package_id`
        LEFT JOIN `package_movement_event_type` pmet
            ON pmet.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
        LEFT JOIN `package_status` ps
            ON ps.`package_status_id` = pm.`package_status_id`
        WHERE b.`run_id` = v_run_id
          AND (
                pmet.`event_type_name` IN ('Placed In SmartLocker', 'Retrieved From SmartLocker', 'Out For Delivery')
             OR ps.`status_name` IN ('Assigned To SmartLocker', 'Placed In SmartLocker', 'SmartLocker Pickup Completed', 'Out For Delivery', 'Delivered', 'Delivered To Address')
          )
    )
    SELECT
        v_run_id,
        b.`package_id`,
        p.`event_timestamp`,
        p.`facility_id`,
        a.`event_timestamp`,
        a.`facility_id`,
        r.`event_timestamp`,
        r.`facility_id`,
        fm.`event_timestamp`,
        fm.`facility_id`
    FROM `stage_pkg_locker_backfill_batch` b
    LEFT JOIN placed_ranked p
        ON p.`run_id` = b.`run_id`
       AND p.`package_id` = b.`package_id`
       AND p.`rn` = 1
    LEFT JOIN assigned_ranked a
        ON a.`run_id` = b.`run_id`
       AND a.`package_id` = b.`package_id`
       AND a.`rn` = 1
    LEFT JOIN retrieved_ranked r
        ON r.`run_id` = b.`run_id`
       AND r.`package_id` = b.`package_id`
       AND r.`rn` = 1
    LEFT JOIN final_mile_ranked fm
        ON fm.`run_id` = b.`run_id`
       AND fm.`package_id` = b.`package_id`
       AND fm.`rn` = 1
    WHERE b.`run_id` = v_run_id;

    /*
      3. Distinct geo requests only once per ZIP/territory combination.
    */
    INSERT INTO `stage_pkg_locker_backfill_geo_request` (
        `run_id`,
        `geo_key`,
        `recipient_territory_id`,
        `recipient_zip5`,
        `recipient_city`,
        `recipient_state_code`
    )
    SELECT DISTINCT
        b.`run_id`,
        CONCAT(
            COALESCE(CAST(b.`recipient_territory_id` AS CHAR), 'NULL'),
            '|',
            COALESCE(b.`recipient_zip5`, 'NULL'),
            '|',
            COALESCE(b.`recipient_state_code`, 'NULL')
        ) AS geo_key,
        b.`recipient_territory_id`,
        b.`recipient_zip5`,
        b.`recipient_city`,
        b.`recipient_state_code`
    FROM `stage_pkg_locker_backfill_batch` b
    WHERE b.`run_id` = v_run_id;

    /*
      4. Resolve nearest locker-capable facility once per geo key.
         This avoids a package x facility x smartlocker fallback scan.
    */
    INSERT INTO `stage_pkg_locker_backfill_geo_resolve` (
        `run_id`,
        `geo_key`,
        `fallback_facility_id`,
        `fallback_locker_location_id`,
        `distance_meters`,
        `resolution_source`
    )
    WITH
    locker_facility_geo AS (
        SELECT
            ll.`locker_location_id`,
            f.`facility_id`,
            f.`territory_id`,
            zg.`latitude`,
            zg.`longitude`
        FROM `lockerlocations` ll
        JOIN `facility` f
            ON f.`facility_id` = ll.`facility_id`
        JOIN `zip_geo` zg
            ON zg.`zip_code` = LEFT(TRIM(f.`zip_code`), 5)
        WHERE EXISTS (
            SELECT 1
            FROM `smartlocker` sl
            WHERE sl.`locker_location_id` = ll.`locker_location_id`
        )
    ),
    request_geo AS (
        SELECT
            gr.`run_id`,
            gr.`geo_key`,
            gr.`recipient_territory_id`,
            gr.`recipient_zip5`,
            zg.`latitude`,
            zg.`longitude`
        FROM `stage_pkg_locker_backfill_geo_request` gr
        LEFT JOIN `zip_geo` zg
            ON zg.`zip_code` = gr.`recipient_zip5`
        WHERE gr.`run_id` = v_run_id
    ),
    geo_ranked AS (
        SELECT
            rg.`run_id`,
            rg.`geo_key`,
            lfg.`facility_id`,
            lfg.`locker_location_id`,
            CASE
                WHEN rg.`recipient_territory_id` IS NOT NULL
                 AND lfg.`territory_id` = rg.`recipient_territory_id` THEN 0
                ELSE 1
            END AS territory_rank,
            CASE
                WHEN rg.`latitude` IS NOT NULL
                 AND rg.`longitude` IS NOT NULL
                 AND lfg.`latitude` IS NOT NULL
                 AND lfg.`longitude` IS NOT NULL
                THEN 6371000 * ACOS(
                    LEAST(
                        1,
                        GREATEST(
                            -1,
                            COS(RADIANS(rg.`latitude`)) * COS(RADIANS(lfg.`latitude`))
                            * COS(RADIANS(lfg.`longitude`) - RADIANS(rg.`longitude`))
                            + SIN(RADIANS(rg.`latitude`)) * SIN(RADIANS(lfg.`latitude`))
                        )
                    )
                )
                ELSE 999999999
            END AS distance_meters,
            ROW_NUMBER() OVER (
                PARTITION BY rg.`run_id`, rg.`geo_key`
                ORDER BY
                    CASE
                        WHEN rg.`recipient_territory_id` IS NOT NULL
                         AND lfg.`territory_id` = rg.`recipient_territory_id` THEN 0
                        ELSE 1
                    END,
                    CASE
                        WHEN rg.`latitude` IS NOT NULL
                         AND rg.`longitude` IS NOT NULL
                         AND lfg.`latitude` IS NOT NULL
                         AND lfg.`longitude` IS NOT NULL
                        THEN 6371000 * ACOS(
                            LEAST(
                                1,
                                GREATEST(
                                    -1,
                                    COS(RADIANS(rg.`latitude`)) * COS(RADIANS(lfg.`latitude`))
                                    * COS(RADIANS(lfg.`longitude`) - RADIANS(rg.`longitude`))
                                    + SIN(RADIANS(rg.`latitude`)) * SIN(RADIANS(lfg.`latitude`))
                                )
                            )
                        )
                        ELSE 999999999
                    END,
                    lfg.`facility_id`,
                    lfg.`locker_location_id`
            ) AS rn
        FROM request_geo rg
        JOIN locker_facility_geo lfg
            ON 1 = 1
    )
    SELECT
        v_run_id,
        gr.`geo_key`,
        gr.`facility_id`,
        gr.`locker_location_id`,
        gr.`distance_meters`,
        CASE
            WHEN gr.`territory_rank` = 0 AND gr.`distance_meters` < 999999999 THEN 'TERRITORY_AND_DISTANCE'
            WHEN gr.`territory_rank` = 0 THEN 'TERRITORY_ONLY'
            WHEN gr.`distance_meters` < 999999999 THEN 'DISTANCE_ONLY'
            ELSE 'LOCKER_LOCATION_FALLBACK'
        END
    FROM geo_ranked gr
    WHERE gr.`rn` = 1;

    /*
      5. Candidate stage for only the real processing batch.
    */
    INSERT INTO `stage_pkg_locker_backfill_candidate` (
        `run_id`,
        `package_id`,
        `recipient_customer_id`,
        `service_type_name`,
        `current_status_name`,
        `route_plan_destination_facility_id`,
        `placed_facility_id`,
        `assigned_facility_id`,
        `latest_final_mile_facility_id`,
        `resolved_destination_facility_id`,
        `resolved_destination_source`,
        `locker_location_id`,
        `assignment_anchor_at`,
        `expires_at`,
        `retrieved_at`,
        `active_assignment_flag`,
        `unresolved_code`,
        `unresolved_detail`
    )
    SELECT
        v_run_id,
        b.`package_id`,
        b.`recipient_customer_id`,
        st.`service_type_name`,
        ps_current.`status_name`,
        prp.`planned_destination_facility_id`,
        mv.`placed_facility_id`,
        mv.`assigned_facility_id`,
        mv.`latest_final_mile_facility_id`,
        CASE
            WHEN mv.`placed_facility_id` IS NOT NULL THEN mv.`placed_facility_id`
            WHEN mv.`assigned_facility_id` IS NOT NULL THEN mv.`assigned_facility_id`
            WHEN prp.`planned_destination_facility_id` IS NOT NULL THEN prp.`planned_destination_facility_id`
            WHEN mv.`latest_final_mile_facility_id` IS NOT NULL THEN mv.`latest_final_mile_facility_id`
            ELSE gr.`fallback_facility_id`
        END AS resolved_destination_facility_id,
        CASE
            WHEN mv.`placed_facility_id` IS NOT NULL THEN 'PLACED_IN_SMARTLOCKER_MOVEMENT'
            WHEN mv.`assigned_facility_id` IS NOT NULL THEN 'ASSIGNED_TO_SMARTLOCKER_MOVEMENT'
            WHEN prp.`planned_destination_facility_id` IS NOT NULL THEN 'PACKAGE_ROUTE_PLAN'
            WHEN mv.`latest_final_mile_facility_id` IS NOT NULL THEN 'LATEST_FINAL_MILE_MOVEMENT'
            WHEN gr.`fallback_facility_id` IS NOT NULL THEN gr.`resolution_source`
            ELSE NULL
        END AS resolved_destination_source,
        CASE
            WHEN mv.`placed_facility_id` IS NOT NULL THEN ll_placed.`locker_location_id`
            WHEN mv.`assigned_facility_id` IS NOT NULL THEN ll_assigned.`locker_location_id`
            WHEN prp.`planned_destination_facility_id` IS NOT NULL THEN ll_route.`locker_location_id`
            WHEN mv.`latest_final_mile_facility_id` IS NOT NULL THEN ll_final.`locker_location_id`
            ELSE gr.`fallback_locker_location_id`
        END AS locker_location_id,
        COALESCE(mv.`placed_at`, mv.`assigned_at`, mv.`latest_final_mile_at`) AS assignment_anchor_at,
        CASE
            WHEN COALESCE(mv.`placed_at`, mv.`assigned_at`, mv.`latest_final_mile_at`) IS NOT NULL
            THEN DATE_ADD(COALESCE(mv.`placed_at`, mv.`assigned_at`, mv.`latest_final_mile_at`), INTERVAL 72 HOUR)
            ELSE NULL
        END AS expires_at,
        mv.`retrieved_at`,
        CASE
            WHEN mv.`retrieved_at` IS NULL THEN 1
            ELSE 0
        END AS active_assignment_flag,
        CASE
            WHEN st.`service_type_name` <> 'SmartLocker' THEN 'NON_SMARTLOCKER_GUARD'
            WHEN COALESCE(mv.`placed_at`, mv.`assigned_at`, mv.`latest_final_mile_at`) IS NULL THEN 'MISSING_ASSIGNMENT_TIMESTAMP'
            WHEN (
                    CASE
                        WHEN mv.`placed_facility_id` IS NOT NULL THEN ll_placed.`locker_location_id`
                        WHEN mv.`assigned_facility_id` IS NOT NULL THEN ll_assigned.`locker_location_id`
                        WHEN prp.`planned_destination_facility_id` IS NOT NULL THEN ll_route.`locker_location_id`
                        WHEN mv.`latest_final_mile_facility_id` IS NOT NULL THEN ll_final.`locker_location_id`
                        ELSE gr.`fallback_locker_location_id`
                    END
                 ) IS NULL THEN 'MISSING_LOCKER_LOCATION'
            ELSE NULL
        END AS unresolved_code,
        CASE
            WHEN st.`service_type_name` <> 'SmartLocker' THEN 'Guardrail failed; package service type is not SmartLocker.'
            WHEN COALESCE(mv.`placed_at`, mv.`assigned_at`, mv.`latest_final_mile_at`) IS NULL
            THEN 'No defensible SmartLocker/final-mile timestamp was found from the staged movement facts.'
            WHEN (
                    CASE
                        WHEN mv.`placed_facility_id` IS NOT NULL THEN ll_placed.`locker_location_id`
                        WHEN mv.`assigned_facility_id` IS NOT NULL THEN ll_assigned.`locker_location_id`
                        WHEN prp.`planned_destination_facility_id` IS NOT NULL THEN ll_route.`locker_location_id`
                        WHEN mv.`latest_final_mile_facility_id` IS NOT NULL THEN ll_final.`locker_location_id`
                        ELSE gr.`fallback_locker_location_id`
                    END
                 ) IS NULL
            THEN 'No locker location could be resolved from movement, route plan, or staged geo fallback.'
            ELSE NULL
        END AS unresolved_detail
    FROM `stage_pkg_locker_backfill_batch` b
    JOIN `package` p
        ON p.`package_id` = b.`package_id`
    JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    JOIN `package_status` ps_current
        ON ps_current.`package_status_id` = p.`package_status_id`
    LEFT JOIN `stage_pkg_locker_backfill_movement` mv
        ON mv.`run_id` = b.`run_id`
       AND mv.`package_id` = b.`package_id`
    LEFT JOIN `package_route_plan` prp
        ON prp.`package_id` = b.`package_id`
    LEFT JOIN `lockerlocations` ll_placed
        ON ll_placed.`facility_id` = mv.`placed_facility_id`
    LEFT JOIN `lockerlocations` ll_assigned
        ON ll_assigned.`facility_id` = mv.`assigned_facility_id`
    LEFT JOIN `lockerlocations` ll_route
        ON ll_route.`facility_id` = prp.`planned_destination_facility_id`
    LEFT JOIN `lockerlocations` ll_final
        ON ll_final.`facility_id` = mv.`latest_final_mile_facility_id`
    LEFT JOIN `stage_pkg_locker_backfill_geo_resolve` gr
        ON gr.`run_id` = b.`run_id`
       AND gr.`geo_key` = CONCAT(
            COALESCE(CAST(b.`recipient_territory_id` AS CHAR), 'NULL'),
            '|',
            COALESCE(b.`recipient_zip5`, 'NULL'),
            '|',
            COALESCE(b.`recipient_state_code`, 'NULL')
       )
    WHERE b.`run_id` = v_run_id
      AND st.`service_type_name` = 'SmartLocker';

    /*
      6. Exclude open blocking incidents found before the assignment anchor.
    */
    UPDATE `stage_pkg_locker_backfill_candidate` c
    JOIN (
        SELECT
            b.`run_id`,
            i.`package_id`,
            MIN(i.`incident_date`) AS first_blocking_incident_at
        FROM `stage_pkg_locker_backfill_batch` b
        JOIN `incident` i
            ON i.`package_id` = b.`package_id`
        JOIN `incident_status` ist
            ON ist.`incident_status_id` = i.`incident_status_id`
        JOIN `incident_type` it
            ON it.`incident_type_id` = i.`incident_type_id`
        WHERE b.`run_id` = v_run_id
          AND ist.`is_closed_status` = 0
          AND COALESCE(it.`blocks_package_movement`, 1) = 1
        GROUP BY b.`run_id`, i.`package_id`
    ) inc
        ON inc.`run_id` = c.`run_id`
       AND inc.`package_id` = c.`package_id`
    SET c.`exclusion_code` = 'OPEN_BLOCKING_INCIDENT',
        c.`exclusion_detail` = CONCAT(
            'Open blocking incident exists at ',
            DATE_FORMAT(inc.`first_blocking_incident_at`, '%Y-%m-%d %H:%i:%s'),
            ' before SmartLocker assignment evidence.'
        )
    WHERE c.`run_id` = v_run_id
      AND c.`unresolved_code` IS NULL
      AND inc.`first_blocking_incident_at` <= c.`assignment_anchor_at`;

    /*
      7. Locker pool only for candidate locker locations in this run.
    */
    INSERT INTO `stage_pkg_locker_backfill_locker_pool` (
        `run_id`,
        `locker_location_id`,
        `locker_id`,
        `locker_status`,
        `has_active_assignment`
    )
    SELECT
        v_run_id,
        sl.`locker_location_id`,
        sl.`locker_id`,
        sl.`locker_status`,
        CASE
            WHEN active_la.`locker_id` IS NULL THEN 0
            ELSE 1
        END AS has_active_assignment
    FROM `smartlocker` sl
    JOIN (
        SELECT DISTINCT
            c.`locker_location_id`
        FROM `stage_pkg_locker_backfill_candidate` c
        WHERE c.`run_id` = v_run_id
          AND c.`locker_location_id` IS NOT NULL
    ) loc
        ON loc.`locker_location_id` = sl.`locker_location_id`
    LEFT JOIN (
        SELECT DISTINCT
            la.`locker_id`
        FROM `lockerassignment` la
        WHERE la.`retrieved_at` IS NULL
    ) active_la
        ON active_la.`locker_id` = sl.`locker_id`;

    /*
      8. Active matching: one active package per locker maximum.
    */
    INSERT INTO `stage_pkg_locker_backfill_match` (
        `run_id`,
        `package_id`,
        `recipient_customer_id`,
        `locker_location_id`,
        `locker_id`,
        `assigned_at`,
        `expires_at`,
        `retrieved_at`,
        `active_assignment_flag`,
        `match_phase`
    )
    WITH
    active_packages AS (
        SELECT
            c.`run_id`,
            c.`package_id`,
            c.`recipient_customer_id`,
            c.`locker_location_id`,
            c.`assignment_anchor_at`,
            c.`expires_at`,
            c.`retrieved_at`,
            ROW_NUMBER() OVER (
                PARTITION BY c.`run_id`, c.`locker_location_id`
                ORDER BY c.`assignment_anchor_at`, c.`package_id`
            ) AS package_rank
        FROM `stage_pkg_locker_backfill_candidate` c
        WHERE c.`run_id` = v_run_id
          AND c.`unresolved_code` IS NULL
          AND c.`exclusion_code` IS NULL
          AND c.`active_assignment_flag` = 1
    ),
    active_lockers AS (
        SELECT
            lp.`run_id`,
            lp.`locker_location_id`,
            lp.`locker_id`,
            ROW_NUMBER() OVER (
                PARTITION BY lp.`run_id`, lp.`locker_location_id`
                ORDER BY
                    CASE
                        WHEN lp.`has_active_assignment` = 0 AND lp.`locker_status` = 'Available' THEN 0
                        WHEN lp.`has_active_assignment` = 0 THEN 1
                        ELSE 2
                    END,
                    lp.`locker_id`
            ) AS locker_rank
        FROM `stage_pkg_locker_backfill_locker_pool` lp
        WHERE lp.`run_id` = v_run_id
          AND lp.`has_active_assignment` = 0
          AND lp.`locker_status` <> 'Out of service'
    )
    SELECT
        ap.`run_id`,
        ap.`package_id`,
        ap.`recipient_customer_id`,
        ap.`locker_location_id`,
        al.`locker_id`,
        ap.`assignment_anchor_at`,
        ap.`expires_at`,
        ap.`retrieved_at`,
        1,
        'ACTIVE'
    FROM active_packages ap
    JOIN active_lockers al
        ON al.`run_id` = ap.`run_id`
       AND al.`locker_location_id` = ap.`locker_location_id`
       AND al.`locker_rank` = ap.`package_rank`;

    /*
      9. Historical matching pass 1: deterministic cycling with overlap protection.
    */
    INSERT INTO `stage_pkg_locker_backfill_match` (
        `run_id`,
        `package_id`,
        `recipient_customer_id`,
        `locker_location_id`,
        `locker_id`,
        `assigned_at`,
        `expires_at`,
        `retrieved_at`,
        `active_assignment_flag`,
        `match_phase`
    )
    WITH
    hist_packages AS (
        SELECT
            c.`run_id`,
            c.`package_id`,
            c.`recipient_customer_id`,
            c.`locker_location_id`,
            c.`assignment_anchor_at`,
            c.`expires_at`,
            c.`retrieved_at`,
            ROW_NUMBER() OVER (
                PARTITION BY c.`run_id`, c.`locker_location_id`
                ORDER BY c.`assignment_anchor_at`, c.`package_id`
            ) AS package_rank
        FROM `stage_pkg_locker_backfill_candidate` c
        WHERE c.`run_id` = v_run_id
          AND c.`unresolved_code` IS NULL
          AND c.`exclusion_code` IS NULL
          AND c.`active_assignment_flag` = 0
    ),
    hist_lockers AS (
        SELECT
            lp.`run_id`,
            lp.`locker_location_id`,
            lp.`locker_id`,
            ROW_NUMBER() OVER (
                PARTITION BY lp.`run_id`, lp.`locker_location_id`
                ORDER BY lp.`locker_id`
            ) AS locker_rank
        FROM `stage_pkg_locker_backfill_locker_pool` lp
        WHERE lp.`run_id` = v_run_id
          AND lp.`locker_status` <> 'Out of service'
    ),
    hist_counts AS (
        SELECT
            hl.`run_id`,
            hl.`locker_location_id`,
            COUNT(*) AS locker_count
        FROM hist_lockers hl
        GROUP BY hl.`run_id`, hl.`locker_location_id`
    ),
    preferred_lockers AS (
        SELECT
            hp.`run_id`,
            hp.`package_id`,
            hp.`recipient_customer_id`,
            hp.`locker_location_id`,
            hp.`assignment_anchor_at`,
            hp.`expires_at`,
            hp.`retrieved_at`,
            hl.`locker_id`
        FROM hist_packages hp
        JOIN hist_counts hc
            ON hc.`run_id` = hp.`run_id`
           AND hc.`locker_location_id` = hp.`locker_location_id`
        JOIN hist_lockers hl
            ON hl.`run_id` = hp.`run_id`
           AND hl.`locker_location_id` = hp.`locker_location_id`
           AND hl.`locker_rank` = 1 + MOD(hp.`package_rank` - 1, hc.`locker_count`)
        WHERE NOT EXISTS (
            SELECT 1
            FROM `lockerassignment` la
            WHERE la.`locker_id` = hl.`locker_id`
              AND hp.`assignment_anchor_at` < COALESCE(la.`retrieved_at`, la.`expires_at`)
              AND COALESCE(hp.`retrieved_at`, hp.`expires_at`) > la.`assigned_at`
        )
    )
    SELECT
        pl.`run_id`,
        pl.`package_id`,
        pl.`recipient_customer_id`,
        pl.`locker_location_id`,
        pl.`locker_id`,
        pl.`assignment_anchor_at`,
        pl.`expires_at`,
        pl.`retrieved_at`,
        0,
        'HIST1'
    FROM preferred_lockers pl
    WHERE NOT EXISTS (
        SELECT 1
        FROM preferred_lockers pl2
        WHERE pl2.`run_id` = pl.`run_id`
          AND pl2.`locker_id` = pl.`locker_id`
          AND pl2.`assignment_anchor_at` < COALESCE(pl.`retrieved_at`, pl.`expires_at`)
          AND COALESCE(pl2.`retrieved_at`, pl2.`expires_at`) > pl.`assignment_anchor_at`
          AND (
                pl2.`assignment_anchor_at` < pl.`assignment_anchor_at`
             OR (
                    pl2.`assignment_anchor_at` = pl.`assignment_anchor_at`
                AND pl2.`package_id` < pl.`package_id`
             )
          )
    );

    /*
      10. Historical matching pass 2: rotate to next deterministic non-overlapping locker.
    */
    INSERT INTO `stage_pkg_locker_backfill_match` (
        `run_id`,
        `package_id`,
        `recipient_customer_id`,
        `locker_location_id`,
        `locker_id`,
        `assigned_at`,
        `expires_at`,
        `retrieved_at`,
        `active_assignment_flag`,
        `match_phase`
    )
    WITH
    hist_remaining AS (
        SELECT
            c.`run_id`,
            c.`package_id`,
            c.`recipient_customer_id`,
            c.`locker_location_id`,
            c.`assignment_anchor_at`,
            c.`expires_at`,
            c.`retrieved_at`,
            ROW_NUMBER() OVER (
                PARTITION BY c.`run_id`, c.`locker_location_id`
                ORDER BY c.`assignment_anchor_at`, c.`package_id`
            ) AS package_rank
        FROM `stage_pkg_locker_backfill_candidate` c
        LEFT JOIN `stage_pkg_locker_backfill_match` m
            ON m.`run_id` = c.`run_id`
           AND m.`package_id` = c.`package_id`
        WHERE c.`run_id` = v_run_id
          AND c.`unresolved_code` IS NULL
          AND c.`exclusion_code` IS NULL
          AND c.`active_assignment_flag` = 0
          AND m.`package_id` IS NULL
    ),
    hist_lockers AS (
        SELECT
            lp.`run_id`,
            lp.`locker_location_id`,
            lp.`locker_id`,
            ROW_NUMBER() OVER (
                PARTITION BY lp.`run_id`, lp.`locker_location_id`
                ORDER BY lp.`locker_id`
            ) AS locker_rank
        FROM `stage_pkg_locker_backfill_locker_pool` lp
        WHERE lp.`run_id` = v_run_id
          AND lp.`locker_status` <> 'Out of service'
    ),
    hist_counts AS (
        SELECT
            hl.`run_id`,
            hl.`locker_location_id`,
            COUNT(*) AS locker_count
        FROM hist_lockers hl
        GROUP BY hl.`run_id`, hl.`locker_location_id`
    ),
    candidate_choices AS (
        SELECT
            hr.`run_id`,
            hr.`package_id`,
            hr.`recipient_customer_id`,
            hr.`locker_location_id`,
            hr.`assignment_anchor_at`,
            hr.`expires_at`,
            hr.`retrieved_at`,
            hl.`locker_id`,
            MOD(
                hl.`locker_rank`
                - (1 + MOD(hr.`package_rank` - 1, hc.`locker_count`))
                + hc.`locker_count`,
                hc.`locker_count`
            ) AS rotation_distance,
            ROW_NUMBER() OVER (
                PARTITION BY hr.`run_id`, hr.`package_id`
                ORDER BY
                    MOD(
                        hl.`locker_rank`
                        - (1 + MOD(hr.`package_rank` - 1, hc.`locker_count`))
                        + hc.`locker_count`,
                        hc.`locker_count`
                    ),
                    hl.`locker_id`
            ) AS choice_rank
        FROM hist_remaining hr
        JOIN hist_counts hc
            ON hc.`run_id` = hr.`run_id`
           AND hc.`locker_location_id` = hr.`locker_location_id`
        JOIN hist_lockers hl
            ON hl.`run_id` = hr.`run_id`
           AND hl.`locker_location_id` = hr.`locker_location_id`
        WHERE NOT EXISTS (
            SELECT 1
            FROM `lockerassignment` la
            WHERE la.`locker_id` = hl.`locker_id`
              AND hr.`assignment_anchor_at` < COALESCE(la.`retrieved_at`, la.`expires_at`)
              AND COALESCE(hr.`retrieved_at`, hr.`expires_at`) > la.`assigned_at`
        )
          AND NOT EXISTS (
            SELECT 1
            FROM `stage_pkg_locker_backfill_match` sm
            WHERE sm.`run_id` = hr.`run_id`
              AND sm.`locker_id` = hl.`locker_id`
              AND hr.`assignment_anchor_at` < COALESCE(sm.`retrieved_at`, sm.`expires_at`)
              AND COALESCE(hr.`retrieved_at`, hr.`expires_at`) > sm.`assigned_at`
        )
    ),
    first_choices AS (
        SELECT
            cc.*
        FROM candidate_choices cc
        WHERE cc.`choice_rank` = 1
    )
    SELECT
        fc.`run_id`,
        fc.`package_id`,
        fc.`recipient_customer_id`,
        fc.`locker_location_id`,
        fc.`locker_id`,
        fc.`assignment_anchor_at`,
        fc.`expires_at`,
        fc.`retrieved_at`,
        0,
        'HIST2'
    FROM first_choices fc
    WHERE NOT EXISTS (
        SELECT 1
        FROM first_choices fc2
        WHERE fc2.`run_id` = fc.`run_id`
          AND fc2.`locker_id` = fc.`locker_id`
          AND fc2.`assignment_anchor_at` < COALESCE(fc.`retrieved_at`, fc.`expires_at`)
          AND COALESCE(fc2.`retrieved_at`, fc2.`expires_at`) > fc.`assignment_anchor_at`
          AND (
                fc2.`assignment_anchor_at` < fc.`assignment_anchor_at`
             OR (
                    fc2.`assignment_anchor_at` = fc.`assignment_anchor_at`
                AND fc2.`package_id` < fc.`package_id`
             )
          )
    );

    UPDATE `stage_pkg_locker_backfill_candidate` c
    LEFT JOIN `stage_pkg_locker_backfill_match` m
        ON m.`run_id` = c.`run_id`
       AND m.`package_id` = c.`package_id`
    SET c.`matched_locker_id` = m.`locker_id`,
        c.`match_phase` = m.`match_phase`,
        c.`selected_assignment_id` = m.`selected_assignment_id`,
        c.`unresolved_code` = CASE
            WHEN c.`unresolved_code` IS NOT NULL THEN c.`unresolved_code`
            WHEN c.`exclusion_code` IS NOT NULL THEN c.`unresolved_code`
            WHEN m.`package_id` IS NULL THEN 'NO_AVAILABLE_LOCKER'
            ELSE NULL
        END,
        c.`unresolved_detail` = CASE
            WHEN c.`unresolved_code` IS NOT NULL THEN c.`unresolved_detail`
            WHEN c.`exclusion_code` IS NOT NULL THEN c.`unresolved_detail`
            WHEN m.`package_id` IS NULL THEN 'No eligible locker remained after active/historical matching rules.'
            ELSE NULL
        END
    WHERE c.`run_id` = v_run_id;

    UPDATE `stage_pkg_locker_backfill_match` m
    JOIN (
        SELECT
            m2.`run_id`,
            m2.`package_id`,
            ROW_NUMBER() OVER (
                PARTITION BY
                    m2.`run_id`,
                    m2.`locker_id`,
                    m2.`recipient_customer_id`,
                    m2.`assigned_at`,
                    m2.`expires_at`,
                    COALESCE(m2.`retrieved_at`, TIMESTAMP('9999-12-31 23:59:59'))
                ORDER BY m2.`package_id`
            ) AS signature_rank
        FROM `stage_pkg_locker_backfill_match` m2
        WHERE m2.`run_id` = v_run_id
    ) ranked
        ON ranked.`run_id` = m.`run_id`
       AND ranked.`package_id` = m.`package_id`
    SET m.`signature_rank` = ranked.`signature_rank`
    WHERE m.`run_id` = v_run_id;

    SELECT COUNT(*) INTO v_match_count
    FROM `stage_pkg_locker_backfill_match`
    WHERE `run_id` = v_run_id;

    IF v_dry_run = 0 THEN
        START TRANSACTION;

        INSERT INTO `stage_pkg_locker_backfill_assignment_existing` (
            `run_id`,
            `package_id`,
            `locker_assignment_id`,
            `assignment_rank`
        )
        WITH
        stage_signatures AS (
            SELECT
                m.`run_id`,
                m.`package_id`,
                m.`locker_id`,
                m.`recipient_customer_id`,
                m.`assigned_at`,
                m.`expires_at`,
                m.`retrieved_at`,
                m.`signature_rank`
            FROM `stage_pkg_locker_backfill_match` m
            WHERE m.`run_id` = v_run_id
        ),
        orphan_assignments AS (
            SELECT
                la.`locker_assignment_id`,
                la.`locker_id`,
                la.`customer_id`,
                la.`assigned_at`,
                la.`expires_at`,
                la.`retrieved_at`,
                ROW_NUMBER() OVER (
                    PARTITION BY
                        la.`locker_id`,
                        la.`customer_id`,
                        la.`assigned_at`,
                        la.`expires_at`,
                        COALESCE(la.`retrieved_at`, TIMESTAMP('9999-12-31 23:59:59'))
                    ORDER BY la.`locker_assignment_id`
                ) AS assignment_rank
            FROM `lockerassignment` la
            LEFT JOIN `package_to_locker` ptl
                ON ptl.`locker_assignment_id` = la.`locker_assignment_id`
            WHERE ptl.`locker_assignment_id` IS NULL
        )
        SELECT
            s.`run_id`,
            s.`package_id`,
            oa.`locker_assignment_id`,
            oa.`assignment_rank`
        FROM stage_signatures s
        JOIN orphan_assignments oa
            ON oa.`locker_id` = s.`locker_id`
           AND oa.`customer_id` = s.`recipient_customer_id`
           AND oa.`assigned_at` = s.`assigned_at`
           AND oa.`expires_at` = s.`expires_at`
           AND COALESCE(oa.`retrieved_at`, TIMESTAMP('9999-12-31 23:59:59')) = COALESCE(s.`retrieved_at`, TIMESTAMP('9999-12-31 23:59:59'))
           AND oa.`assignment_rank` = s.`signature_rank`;

        UPDATE `stage_pkg_locker_backfill_match` m
        JOIN `stage_pkg_locker_backfill_assignment_existing` ae
            ON ae.`run_id` = m.`run_id`
           AND ae.`package_id` = m.`package_id`
        SET m.`selected_assignment_id` = ae.`locker_assignment_id`
        WHERE m.`run_id` = v_run_id;

        INSERT INTO `stage_pkg_locker_backfill_insert_queue` (
            `run_id`,
            `package_id`,
            `existing_signature_count`,
            `insert_rank`
        )
        WITH
        existing_counts AS (
            SELECT
                m.`run_id`,
                m.`locker_id`,
                m.`recipient_customer_id`,
                m.`assigned_at`,
                m.`expires_at`,
                m.`retrieved_at`,
                COUNT(*) AS existing_signature_count
            FROM `stage_pkg_locker_backfill_match` m
            JOIN `stage_pkg_locker_backfill_assignment_existing` ae
                ON ae.`run_id` = m.`run_id`
               AND ae.`package_id` = m.`package_id`
            WHERE m.`run_id` = v_run_id
            GROUP BY
                m.`run_id`,
                m.`locker_id`,
                m.`recipient_customer_id`,
                m.`assigned_at`,
                m.`expires_at`,
                m.`retrieved_at`
        ),
        queue_ranked AS (
            SELECT
                m.`run_id`,
                m.`package_id`,
                COALESCE(ec.`existing_signature_count`, 0) AS existing_signature_count,
                ROW_NUMBER() OVER (
                    PARTITION BY
                        m.`run_id`,
                        m.`locker_id`,
                        m.`recipient_customer_id`,
                        m.`assigned_at`,
                        m.`expires_at`,
                        COALESCE(m.`retrieved_at`, TIMESTAMP('9999-12-31 23:59:59'))
                    ORDER BY m.`signature_rank`
                ) AS insert_rank
            FROM `stage_pkg_locker_backfill_match` m
            LEFT JOIN existing_counts ec
                ON ec.`run_id` = m.`run_id`
               AND ec.`locker_id` = m.`locker_id`
               AND ec.`recipient_customer_id` = m.`recipient_customer_id`
               AND ec.`assigned_at` = m.`assigned_at`
               AND ec.`expires_at` = m.`expires_at`
               AND COALESCE(ec.`retrieved_at`, TIMESTAMP('9999-12-31 23:59:59')) = COALESCE(m.`retrieved_at`, TIMESTAMP('9999-12-31 23:59:59'))
            WHERE m.`run_id` = v_run_id
              AND m.`selected_assignment_id` IS NULL
        )
        SELECT
            qr.`run_id`,
            qr.`package_id`,
            qr.`existing_signature_count`,
            qr.`insert_rank`
        FROM queue_ranked qr;

        INSERT INTO `lockerassignment` (
            `locker_id`,
            `assigned_at`,
            `expires_at`,
            `retrieved_at`,
            `customer_id`
        )
        SELECT
            m.`locker_id`,
            m.`assigned_at`,
            m.`expires_at`,
            m.`retrieved_at`,
            m.`recipient_customer_id`
        FROM `stage_pkg_locker_backfill_match` m
        JOIN `stage_pkg_locker_backfill_insert_queue` iq
            ON iq.`run_id` = m.`run_id`
           AND iq.`package_id` = m.`package_id`
        WHERE m.`run_id` = v_run_id
        ORDER BY
            m.`locker_id`,
            m.`recipient_customer_id`,
            m.`assigned_at`,
            m.`expires_at`,
            COALESCE(m.`retrieved_at`, TIMESTAMP('9999-12-31 23:59:59')),
            iq.`insert_rank`;

        SET v_inserted_lockerassignment_count = ROW_COUNT();

        WITH orphan_assignments AS (
            SELECT
                la.`locker_assignment_id`,
                la.`locker_id`,
                la.`customer_id`,
                la.`assigned_at`,
                la.`expires_at`,
                la.`retrieved_at`,
                ROW_NUMBER() OVER (
                    PARTITION BY
                        la.`locker_id`,
                        la.`customer_id`,
                        la.`assigned_at`,
                        la.`expires_at`,
                        COALESCE(la.`retrieved_at`, TIMESTAMP('9999-12-31 23:59:59'))
                    ORDER BY la.`locker_assignment_id`
                ) AS assignment_rank
            FROM `lockerassignment` la
            LEFT JOIN `package_to_locker` ptl
                ON ptl.`locker_assignment_id` = la.`locker_assignment_id`
            WHERE ptl.`locker_assignment_id` IS NULL
        ),
        mapped AS (
            SELECT
                m.`run_id`,
                m.`package_id`,
                oa.`locker_assignment_id`
            FROM `stage_pkg_locker_backfill_match` m
            JOIN `stage_pkg_locker_backfill_insert_queue` iq2
                ON iq2.`run_id` = m.`run_id`
               AND iq2.`package_id` = m.`package_id`
            JOIN orphan_assignments oa
                ON oa.`locker_id` = m.`locker_id`
               AND oa.`customer_id` = m.`recipient_customer_id`
               AND oa.`assigned_at` = m.`assigned_at`
               AND oa.`expires_at` = m.`expires_at`
               AND COALESCE(oa.`retrieved_at`, TIMESTAMP('9999-12-31 23:59:59')) = COALESCE(m.`retrieved_at`, TIMESTAMP('9999-12-31 23:59:59'))
               AND oa.`assignment_rank` = iq2.`existing_signature_count` + iq2.`insert_rank`
            WHERE m.`run_id` = v_run_id
        )
        UPDATE `stage_pkg_locker_backfill_insert_queue` iq
        JOIN mapped
            ON mapped.`run_id` = iq.`run_id`
           AND mapped.`package_id` = iq.`package_id`
        SET iq.`locker_assignment_id` = mapped.`locker_assignment_id`
        WHERE iq.`run_id` = v_run_id;

        UPDATE `stage_pkg_locker_backfill_match` m
        JOIN `stage_pkg_locker_backfill_insert_queue` iq
            ON iq.`run_id` = m.`run_id`
           AND iq.`package_id` = m.`package_id`
        SET m.`selected_assignment_id` = iq.`locker_assignment_id`
        WHERE m.`run_id` = v_run_id
          AND m.`selected_assignment_id` IS NULL;

        SELECT COUNT(*) INTO v_unmatched_assignment_count
        FROM `stage_pkg_locker_backfill_match`
        WHERE `run_id` = v_run_id
          AND `selected_assignment_id` IS NULL;

        IF v_unmatched_assignment_count > 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'One or more staged SmartLocker matches could not be mapped to lockerassignment rows.';
        END IF;

        INSERT INTO `package_to_locker` (
            `locker_assignment_id`,
            `package_id`,
            `assigned_at`,
            `customer_id`
        )
        SELECT
            m.`selected_assignment_id`,
            m.`package_id`,
            m.`assigned_at`,
            m.`recipient_customer_id`
        FROM `stage_pkg_locker_backfill_match` m
        LEFT JOIN `package_to_locker` ptl
            ON ptl.`package_id` = m.`package_id`
        WHERE m.`run_id` = v_run_id
          AND ptl.`package_id` IS NULL;

        SET v_inserted_package_to_locker_count = ROW_COUNT();

        SELECT COUNT(*) INTO v_missing_package_link_count
        FROM `stage_pkg_locker_backfill_match` m
        LEFT JOIN `package_to_locker` ptl
            ON ptl.`package_id` = m.`package_id`
           AND ptl.`locker_assignment_id` = m.`selected_assignment_id`
        WHERE m.`run_id` = v_run_id
          AND ptl.`package_id` IS NULL;

        IF v_missing_package_link_count > 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'One or more staged SmartLocker matches did not receive a package_to_locker link.';
        END IF;

        UPDATE `smartlocker` sl
        LEFT JOIN (
            SELECT
                la.`locker_id`,
                COUNT(*) AS active_assignment_count
            FROM `lockerassignment` la
            WHERE la.`retrieved_at` IS NULL
            GROUP BY la.`locker_id`
        ) active_la
            ON active_la.`locker_id` = sl.`locker_id`
        SET sl.`locker_status` = CASE
            WHEN sl.`locker_status` NOT IN ('Available', 'Occupied') THEN sl.`locker_status`
            WHEN COALESCE(active_la.`active_assignment_count`, 0) > 0 THEN 'Occupied'
            ELSE 'Available'
        END;

        COMMIT;
    END IF;

    UPDATE `stage_pkg_locker_backfill_run`
    SET `completed_at` = CURRENT_TIMESTAMP,
        `procedure_status` = 'COMPLETED',
        `candidate_count` = v_batch_candidate_count,
        `match_count` = v_match_count,
        `lockerassignment_inserted_count` = v_inserted_lockerassignment_count,
        `package_to_locker_inserted_count` = v_inserted_package_to_locker_count,
        `message` = CASE
            WHEN v_dry_run = 1 THEN 'Dry run completed.'
            ELSE 'Backfill completed.'
        END
    WHERE `run_id` = v_run_id;

    /*
      Validation result sets.
    */
    SELECT
        COUNT(*) AS `total_unlinked_smartlocker_candidates_in_batch`
    FROM `stage_pkg_locker_backfill_batch`
    WHERE `run_id` = v_run_id;

    SELECT
        COUNT(*) AS `already_linked_smartlocker_package_count`
    FROM `package` p
    JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    JOIN `package_to_locker` ptl
        ON ptl.`package_id` = p.`package_id`
    WHERE st.`service_type_name` = 'SmartLocker';

    SELECT
        COUNT(*) AS `matched_package_count`,
        SUM(CASE WHEN `active_assignment_flag` = 1 THEN 1 ELSE 0 END) AS `matched_active_package_count`,
        SUM(CASE WHEN `active_assignment_flag` = 0 THEN 1 ELSE 0 END) AS `matched_historical_package_count`
    FROM `stage_pkg_locker_backfill_match`
    WHERE `run_id` = v_run_id;

    SELECT
        `lockerassignment_inserted_count`,
        `package_to_locker_inserted_count`
    FROM `stage_pkg_locker_backfill_run`
    WHERE `run_id` = v_run_id;

    SELECT
        `unresolved_code`,
        COUNT(*) AS `package_count`
    FROM `stage_pkg_locker_backfill_candidate`
    WHERE `run_id` = v_run_id
      AND `unresolved_code` IS NOT NULL
    GROUP BY `unresolved_code`
    ORDER BY `package_count` DESC, `unresolved_code`;

    SELECT
        `exclusion_code`,
        COUNT(*) AS `package_count`
    FROM `stage_pkg_locker_backfill_candidate`
    WHERE `run_id` = v_run_id
      AND `exclusion_code` IS NOT NULL
    GROUP BY `exclusion_code`
    ORDER BY `package_count` DESC, `exclusion_code`;

    SELECT
        HEX(c.`package_id`) AS `package_id_hex`,
        HEX(c.`recipient_customer_id`) AS `recipient_customer_id_hex`,
        c.`current_status_name`,
        c.`resolved_destination_source`,
        c.`locker_location_id`,
        c.`assignment_anchor_at`,
        c.`retrieved_at`,
        c.`unresolved_code`,
        c.`unresolved_detail`,
        c.`exclusion_code`,
        c.`exclusion_detail`
    FROM `stage_pkg_locker_backfill_candidate` c
    WHERE c.`run_id` = v_run_id
      AND (
            c.`unresolved_code` IS NOT NULL
         OR c.`exclusion_code` IS NOT NULL
      )
    ORDER BY c.`assignment_anchor_at`, c.`package_id`;

    SELECT
        COUNT(*) AS `inconsistent_non_smartlocker_package_count`
    FROM `package` p
    JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    JOIN `package_status` ps
        ON ps.`package_status_id` = p.`package_status_id`
    WHERE st.`service_type_name` <> 'SmartLocker'
      AND (
            ps.`status_name` IN ('Assigned To SmartLocker', 'Placed In SmartLocker', 'SmartLocker Pickup Completed')
         OR EXISTS (
                SELECT 1
                FROM `package_to_locker` ptl
                WHERE ptl.`package_id` = p.`package_id`
            )
         OR EXISTS (
                SELECT 1
                FROM `package_movement` pm
                JOIN `package_movement_event_type` pmet
                    ON pmet.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
                WHERE pm.`package_id` = p.`package_id`
                  AND pmet.`event_type_name` IN ('Placed In SmartLocker', 'Retrieved From SmartLocker')
            )
      );

    SELECT
        HEX(p.`package_id`) AS `package_id_hex`,
        st.`service_type_name`,
        ps.`status_name` AS `current_status_name`,
        EXISTS (
            SELECT 1
            FROM `package_to_locker` ptl
            WHERE ptl.`package_id` = p.`package_id`
        ) AS `has_package_to_locker`,
        EXISTS (
            SELECT 1
            FROM `package_movement` pm
            JOIN `package_movement_event_type` pmet
                ON pmet.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
            WHERE pm.`package_id` = p.`package_id`
              AND pmet.`event_type_name` IN ('Placed In SmartLocker', 'Retrieved From SmartLocker')
        ) AS `has_smartlocker_movement_evidence`
    FROM `package` p
    JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    JOIN `package_status` ps
        ON ps.`package_status_id` = p.`package_status_id`
    WHERE st.`service_type_name` <> 'SmartLocker'
      AND (
            ps.`status_name` IN ('Assigned To SmartLocker', 'Placed In SmartLocker', 'SmartLocker Pickup Completed')
         OR EXISTS (
                SELECT 1
                FROM `package_to_locker` ptl
                WHERE ptl.`package_id` = p.`package_id`
            )
         OR EXISTS (
                SELECT 1
                FROM `package_movement` pm
                JOIN `package_movement_event_type` pmet
                    ON pmet.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
                WHERE pm.`package_id` = p.`package_id`
                  AND pmet.`event_type_name` IN ('Placed In SmartLocker', 'Retrieved From SmartLocker')
            )
      )
    ORDER BY p.`received_date`, p.`package_id`;

    SELECT
        sl.`locker_id`,
        COUNT(*) AS `active_assignment_count`
    FROM `smartlocker` sl
    JOIN `lockerassignment` la
        ON la.`locker_id` = sl.`locker_id`
       AND la.`retrieved_at` IS NULL
    GROUP BY sl.`locker_id`
    HAVING COUNT(*) > 1
    ORDER BY sl.`locker_id`;

    SELECT
        la.`locker_assignment_id`,
        la.`locker_id`,
        HEX(la.`customer_id`) AS `customer_id_hex`,
        la.`assigned_at`,
        la.`expires_at`,
        la.`retrieved_at`
    FROM `lockerassignment` la
    LEFT JOIN `package_to_locker` ptl
        ON ptl.`locker_assignment_id` = la.`locker_assignment_id`
    WHERE ptl.`locker_assignment_id` IS NULL
    ORDER BY la.`locker_assignment_id`;

    SELECT
        HEX(ptl.`package_id`) AS `package_id_hex`,
        ptl.`locker_assignment_id`,
        HEX(ptl.`customer_id`) AS `package_to_locker_customer_id_hex`,
        HEX(p.`recipient_customer_id`) AS `package_recipient_customer_id_hex`,
        HEX(la.`customer_id`) AS `lockerassignment_customer_id_hex`
    FROM `package_to_locker` ptl
    JOIN `package` p
        ON p.`package_id` = ptl.`package_id`
    JOIN `lockerassignment` la
        ON la.`locker_assignment_id` = ptl.`locker_assignment_id`
    WHERE ptl.`customer_id` <> p.`recipient_customer_id`
       OR ptl.`customer_id` <> la.`customer_id`
       OR ptl.`assigned_at` <> la.`assigned_at`
    ORDER BY ptl.`locker_assignment_id`;

    SELECT
        COUNT(*) AS `remaining_unlinked_smartlocker_packages_after_batch`
    FROM `package` p
    JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    LEFT JOIN `package_to_locker` ptl
        ON ptl.`package_id` = p.`package_id`
    WHERE st.`service_type_name` = 'SmartLocker'
      AND ptl.`package_id` IS NULL;

    SELECT
        sl.`locker_status`,
        COUNT(*) AS `locker_count`,
        SUM(CASE WHEN COALESCE(active_la.`active_assignment_count`, 0) > 0 THEN 1 ELSE 0 END) AS `lockers_with_active_assignment`
    FROM `smartlocker` sl
    LEFT JOIN (
        SELECT
            la.`locker_id`,
            COUNT(*) AS active_assignment_count
        FROM `lockerassignment` la
        WHERE la.`retrieved_at` IS NULL
        GROUP BY la.`locker_id`
    ) active_la
        ON active_la.`locker_id` = sl.`locker_id`
    GROUP BY sl.`locker_status`
    ORDER BY sl.`locker_status`;

    IF v_keep_stage = 0 THEN
        DELETE FROM `stage_pkg_locker_backfill_insert_queue` WHERE `run_id` = v_run_id;
        DELETE FROM `stage_pkg_locker_backfill_assignment_existing` WHERE `run_id` = v_run_id;
        DELETE FROM `stage_pkg_locker_backfill_match` WHERE `run_id` = v_run_id;
        DELETE FROM `stage_pkg_locker_backfill_locker_pool` WHERE `run_id` = v_run_id;
        DELETE FROM `stage_pkg_locker_backfill_candidate` WHERE `run_id` = v_run_id;
        DELETE FROM `stage_pkg_locker_backfill_geo_resolve` WHERE `run_id` = v_run_id;
        DELETE FROM `stage_pkg_locker_backfill_geo_request` WHERE `run_id` = v_run_id;
        DELETE FROM `stage_pkg_locker_backfill_movement` WHERE `run_id` = v_run_id;
        DELETE FROM `stage_pkg_locker_backfill_batch` WHERE `run_id` = v_run_id;
        DELETE FROM `stage_pkg_locker_backfill_run` WHERE `run_id` = v_run_id;
    END IF;
END $$

DELIMITER ;

/*
  Example calls.
  Uncomment the one you want to run in MySQL Workbench.

  -- CALL `pkg_locker_BackfillSmartLockerAssignments`(1000, 1, 1);
  -- CALL `pkg_locker_BackfillSmartLockerAssignments`(1000, 0, 0);
*/
