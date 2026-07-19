USE `postal_bi_system`;

/*
Set-based, paginated shipping_cost backfill for large package batches.

Notes about schema adaptation:
  - shipping_cost.package_id is the primary key, so replacement mode uses
    INSERT ... ON DUPLICATE KEY UPDATE.
  - shippingdetails.estimated_delivery_distance is trusted first when positive.
  - package_route_plan is validated before being treated as authoritative.
  - Facility geography is resolved through facility -> territory -> zip_geo.
  - SmartLocker destinations still resolve to Post Office facilities in the
    current schema, but locker-capable facilities are preferred when possible.
  - Shipping losses are intentional and preserved; no profitability enforcement
    is introduced anywhere in this script.
*/

/*
Permanent audit, staging, and cache tables.
*/
CREATE TABLE IF NOT EXISTS `shipping_cost_backfill_batch` (
    `batch_id` BIGINT NOT NULL AUTO_INCREMENT,
    `started_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `completed_at` DATETIME DEFAULT NULL,
    `batch_status` VARCHAR(20) NOT NULL DEFAULT 'STARTED',
    `requested_batch_size` INT NOT NULL,
    `staged_count` INT NOT NULL DEFAULT 0,
    `merged_count` INT NOT NULL DEFAULT 0,
    `error_count` INT NOT NULL DEFAULT 0,
    `loss_count` INT NOT NULL DEFAULT 0,
    `message` VARCHAR(255) DEFAULT NULL,
    `created_at` TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at` DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`batch_id`),
    KEY `idx_shipping_cost_backfill_batch_status` (`batch_status`, `started_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `shipping_cost_calculation_stage` (
    `batch_id` BIGINT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `package_received_date` DATETIME DEFAULT NULL,
    `package_created_at` DATETIME DEFAULT NULL,
    `package_updated_at` DATETIME DEFAULT NULL,
    `service_type_id` INT DEFAULT NULL,
    `service_type_name` VARCHAR(30) DEFAULT NULL,
    `package_flow_type_id` INT DEFAULT NULL,
    `package_flow_type_name` VARCHAR(30) DEFAULT NULL,
    `route_plan_origin_facility_id` INT DEFAULT NULL,
    `route_plan_origin_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `route_plan_destination_facility_id` INT DEFAULT NULL,
    `route_plan_destination_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `origin_facility_id` INT DEFAULT NULL,
    `destination_facility_id` INT DEFAULT NULL,
    `origin_facility_source` VARCHAR(50) DEFAULT NULL,
    `destination_facility_source` VARCHAR(50) DEFAULT NULL,
    `distance_source` VARCHAR(50) DEFAULT NULL,
    `route_resolution_status` VARCHAR(50) DEFAULT NULL,
    `route_resolution_message` VARCHAR(255) DEFAULT NULL,
    `route_plan_valid` TINYINT(1) NOT NULL DEFAULT 0,
    `route_plan_validation_message` VARCHAR(255) DEFAULT NULL,
    `sender_territory_id` INT DEFAULT NULL,
    `recipient_territory_id` INT DEFAULT NULL,
    `sender_zip5` CHAR(5) DEFAULT NULL,
    `recipient_zip5` CHAR(5) DEFAULT NULL,
    `sender_customer_id` BINARY(16) DEFAULT NULL,
    `sender_business_id` BINARY(16) DEFAULT NULL,
    `recipient_customer_id` BINARY(16) DEFAULT NULL,
    `sender_customer_preferred_facility_id` INT DEFAULT NULL,
    `sender_business_preferred_facility_id` INT DEFAULT NULL,
    `recipient_preferred_facility_id` INT DEFAULT NULL,
    `sender_business_territory_id` INT DEFAULT NULL,
    `sender_business_zip5` CHAR(5) DEFAULT NULL,
    `distance_miles` DECIMAL(10,2) DEFAULT NULL,
    `weight_oz` DECIMAL(8,2) DEFAULT NULL,
    `length_in` DECIMAL(8,2) DEFAULT NULL,
    `width_in` DECIMAL(8,2) DEFAULT NULL,
    `height_in` DECIMAL(8,2) DEFAULT NULL,
    `volume_cubic_in` DECIMAL(18,2) DEFAULT NULL,
    `longest_dimension_in` DECIMAL(8,2) DEFAULT NULL,
    `shortest_dimension_in` DECIMAL(8,2) DEFAULT NULL,
    `is_awkward_package` TINYINT(1) NOT NULL DEFAULT 0,
    `material_cost` DECIMAL(12,2) DEFAULT NULL,
    `transportation_cost` DECIMAL(12,2) DEFAULT NULL,
    `internal_cost` DECIMAL(12,2) DEFAULT NULL,
    `loss_random_value` DECIMAL(10,4) DEFAULT NULL,
    `markup_random_value` DECIMAL(10,4) DEFAULT NULL,
    `loss_discount_random_value` DECIMAL(10,4) DEFAULT NULL,
    `loss_score` DECIMAL(10,4) DEFAULT NULL,
    `is_shipping_loss` TINYINT(1) NOT NULL DEFAULT 0,
    `loss_reason` VARCHAR(255) DEFAULT NULL,
    `actual_shipping_charge` DECIMAL(8,2) DEFAULT NULL,
    `shipping_margin` DECIMAL(12,2) DEFAULT NULL,
    `calculation_status` VARCHAR(20) NOT NULL DEFAULT 'STAGED',
    `calculation_message` VARCHAR(255) DEFAULT NULL,
    `created_at` TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at` DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`batch_id`, `package_id`),
    KEY `idx_sc_calc_stage_package_id` (`package_id`),
    KEY `idx_sc_calc_stage_status` (`batch_id`, `calculation_status`),
    KEY `idx_sc_calc_stage_loss` (`batch_id`, `is_shipping_loss`),
    KEY `idx_sc_calc_stage_service_flow` (`batch_id`, `service_type_name`, `package_flow_type_name`),
    KEY `idx_sc_calc_stage_route_status` (`batch_id`, `route_resolution_status`),
    KEY `idx_sc_calc_stage_distance_source` (`batch_id`, `distance_source`),
    KEY `idx_sc_calc_stage_origin_destination` (`origin_facility_id`, `destination_facility_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `shipping_cost_nearest_facility_cache` (
    `territory_id` INT NOT NULL,
    `zip5` CHAR(5) NOT NULL,
    `need_code` VARCHAR(30) NOT NULL,
    `facility_id` INT NOT NULL,
    `facility_type_name` VARCHAR(80) NOT NULL,
    `locker_capable_flag` TINYINT(1) NOT NULL DEFAULT 0,
    `distance_miles` DECIMAL(10,2) DEFAULT NULL,
    `candidate_rank` INT NOT NULL,
    `created_at` TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at` DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`need_code`, `territory_id`, `zip5`, `candidate_rank`),
    KEY `idx_sc_nfc_territory_need` (`territory_id`, `need_code`),
    KEY `idx_sc_nfc_facility_id` (`facility_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

/*
Guarded additive schema updates for existing environments.
*/
SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_backfill_batch'
              AND `column_name` = 'max_staged_package_id'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_backfill_batch` ADD COLUMN `max_staged_package_id` BINARY(16) NULL AFTER `loss_count`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_backfill_batch'
              AND `column_name` = 'next_after_package_id'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_backfill_batch` ADD COLUMN `next_after_package_id` BINARY(16) NULL AFTER `max_staged_package_id`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'route_plan_origin_facility_id'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `route_plan_origin_facility_id` INT NULL AFTER `package_flow_type_name`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'route_plan_origin_facility_type_name'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `route_plan_origin_facility_type_name` VARCHAR(80) NULL AFTER `route_plan_origin_facility_id`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'route_plan_destination_facility_id'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `route_plan_destination_facility_id` INT NULL AFTER `route_plan_origin_facility_type_name`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'route_plan_destination_facility_type_name'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `route_plan_destination_facility_type_name` VARCHAR(80) NULL AFTER `route_plan_destination_facility_id`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'origin_facility_source'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `origin_facility_source` VARCHAR(50) NULL AFTER `destination_facility_id`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'destination_facility_source'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `destination_facility_source` VARCHAR(50) NULL AFTER `origin_facility_source`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'distance_source'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `distance_source` VARCHAR(50) NULL AFTER `destination_facility_source`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'route_resolution_status'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `route_resolution_status` VARCHAR(50) NULL AFTER `distance_source`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'route_resolution_message'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `route_resolution_message` VARCHAR(255) NULL AFTER `route_resolution_status`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'route_plan_valid'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `route_plan_valid` TINYINT(1) NOT NULL DEFAULT 0 AFTER `route_resolution_message`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'route_plan_validation_message'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `route_plan_validation_message` VARCHAR(255) NULL AFTER `route_plan_valid`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'sender_zip5'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `sender_zip5` CHAR(5) NULL AFTER `recipient_territory_id`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'recipient_zip5'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `recipient_zip5` CHAR(5) NULL AFTER `sender_zip5`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @ddl = (
    SELECT IF(
        EXISTS (
            SELECT 1
            FROM `information_schema`.`columns`
            WHERE `table_schema` = DATABASE()
              AND `table_name` = 'shipping_cost_calculation_stage'
              AND `column_name` = 'sender_business_zip5'
        ),
        'SELECT 1',
        'ALTER TABLE `shipping_cost_calculation_stage` ADD COLUMN `sender_business_zip5` CHAR(5) NULL AFTER `sender_business_territory_id`'
    )
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

DELIMITER $$

DROP PROCEDURE IF EXISTS `pkg_cost_BackfillShippingCosts` $$

CREATE PROCEDURE `pkg_cost_BackfillShippingCosts`(
    IN p_batch_size INT,
    IN p_replace_existing TINYINT,
    IN p_after_package_id BINARY(16)
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_batch_id BIGINT DEFAULT NULL;
    DECLARE v_effective_batch_size INT DEFAULT 10000;
    DECLARE v_mail_processing_type_id INT DEFAULT NULL;
    DECLARE v_post_type_id INT DEFAULT NULL;
    DECLARE v_staged_count INT DEFAULT 0;
    DECLARE v_ready_count INT DEFAULT 0;
    DECLARE v_error_count INT DEFAULT 0;
    DECLARE v_merged_count INT DEFAULT 0;
    DECLARE v_loss_count INT DEFAULT 0;
    DECLARE v_max_staged_package_id BINARY(16) DEFAULT NULL;
    DECLARE v_next_after_package_id BINARY(16) DEFAULT NULL;
    DECLARE v_sqlstate CHAR(5) DEFAULT '00000';
    DECLARE v_mysql_errno INT DEFAULT 0;
    DECLARE v_message_text TEXT DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1
            v_sqlstate = RETURNED_SQLSTATE,
            v_mysql_errno = MYSQL_ERRNO,
            v_message_text = MESSAGE_TEXT;

        ROLLBACK;

        IF v_batch_id IS NOT NULL THEN
            UPDATE `shipping_cost_backfill_batch`
            SET `completed_at` = CURRENT_TIMESTAMP,
                `batch_status` = 'FAILED',
                `staged_count` = v_staged_count,
                `merged_count` = v_merged_count,
                `error_count` = v_error_count,
                `loss_count` = v_loss_count,
                `max_staged_package_id` = v_max_staged_package_id,
                `next_after_package_id` = v_next_after_package_id,
                `message` = LEFT(
                    CONCAT(
                        'FAILED [',
                        COALESCE(v_mysql_errno, 0),
                        '/',
                        COALESCE(v_sqlstate, '00000'),
                        ']: ',
                        COALESCE(v_message_text, 'Unknown SQL exception.')
                    ),
                    255
                )
            WHERE `batch_id` = v_batch_id;
        END IF;

        RESIGNAL;
    END;

    IF p_batch_size IS NOT NULL AND p_batch_size > 0 THEN
        SET v_effective_batch_size = p_batch_size;
    END IF;

    IF p_replace_existing IS NULL THEN
        SET p_replace_existing = 0;
    END IF;

    SELECT ft.`facility_type_id`
    INTO v_mail_processing_type_id
    FROM `facility_type` ft
    WHERE ft.`is_active` = 1
      AND (
          ft.`facility_type_code` = 'MAIL_PROC'
          OR ft.`facility_type_name` = 'Mail Processing'
      )
    ORDER BY (ft.`facility_type_code` = 'MAIL_PROC') DESC, ft.`facility_type_id`
    LIMIT 1;

    SELECT ft.`facility_type_id`
    INTO v_post_type_id
    FROM `facility_type` ft
    WHERE ft.`is_active` = 1
      AND (
          ft.`facility_type_code` = 'POST'
          OR ft.`facility_type_name` = 'Post Office'
      )
    ORDER BY (ft.`facility_type_code` = 'POST') DESC, ft.`facility_type_id`
    LIMIT 1;

    START TRANSACTION;

    INSERT INTO `shipping_cost_backfill_batch` (
        `started_at`,
        `batch_status`,
        `requested_batch_size`,
        `message`
    )
    VALUES (
        CURRENT_TIMESTAMP,
        'STARTED',
        v_effective_batch_size,
        'Batch created'
    );

    SET v_batch_id = LAST_INSERT_ID();

    COMMIT;

    START TRANSACTION;

    DELETE FROM `shipping_cost_nearest_facility_cache`;

    INSERT INTO `shipping_cost_nearest_facility_cache` (
        `territory_id`,
        `zip5`,
        `need_code`,
        `facility_id`,
        `facility_type_name`,
        `locker_capable_flag`,
        `distance_miles`,
        `candidate_rank`
    )
    SELECT
        ranked.`territory_id`,
        ranked.`zip5`,
        ranked.`need_code`,
        ranked.`facility_id`,
        ranked.`facility_type_name`,
        ranked.`locker_capable_flag`,
        ranked.`distance_miles`,
        ranked.`candidate_rank`
    FROM (
        SELECT
            source_geo.`territory_id`,
            source_geo.`zip5`,
            need.`need_code`,
            candidate_base.`facility_id`,
            candidate_base.`facility_type_name`,
            candidate_base.`locker_capable_flag`,
            CASE
                WHEN source_geo.`src_latitude` IS NOT NULL
                 AND source_geo.`src_longitude` IS NOT NULL
                 AND candidate_base.`facility_latitude` IS NOT NULL
                 AND candidate_base.`facility_longitude` IS NOT NULL
                THEN ROUND(
                    ST_Distance_Sphere(
                        POINT(candidate_base.`facility_longitude`, candidate_base.`facility_latitude`),
                        POINT(source_geo.`src_longitude`, source_geo.`src_latitude`)
                    ) / 1609.344,
                    2
                )
                ELSE candidate_base.`distance_miles`
            END AS `distance_miles`,
            ROW_NUMBER() OVER (
                PARTITION BY source_geo.`territory_id`, source_geo.`zip5`, need.`need_code`
                ORDER BY
                    CASE
                        WHEN candidate_base.`facility_territory_id` = source_geo.`territory_id` THEN 0
                        ELSE 1
                    END,
                    CASE
                        WHEN candidate_base.`has_geo` = 1 THEN 0
                        ELSE 1
                    END,
                    CASE
                        WHEN source_geo.`src_latitude` IS NOT NULL
                         AND source_geo.`src_longitude` IS NOT NULL
                         AND candidate_base.`facility_latitude` IS NOT NULL
                         AND candidate_base.`facility_longitude` IS NOT NULL
                        THEN ROUND(
                            ST_Distance_Sphere(
                                POINT(candidate_base.`facility_longitude`, candidate_base.`facility_latitude`),
                                POINT(source_geo.`src_longitude`, source_geo.`src_latitude`)
                            ) / 1609.344,
                            2
                        )
                        ELSE candidate_base.`distance_miles`
                    END,
                    candidate_base.`facility_id`
            ) AS `candidate_rank`
        FROM (
            SELECT
                t.`territory_id`,
                LEFT(TRIM(t.`zip_code`), 5) AS `zip5`,
                zg.`latitude` AS `src_latitude`,
                zg.`longitude` AS `src_longitude`
            FROM `territory` t
            LEFT JOIN `zip_geo` zg
                ON zg.`zip_code` = LEFT(TRIM(t.`zip_code`), 5)
            WHERE t.`territory_id` IS NOT NULL
              AND t.`zip_code` IS NOT NULL
              AND LEFT(TRIM(t.`zip_code`), 5) <> ''
        ) source_geo
        CROSS JOIN (
            SELECT 'SEND_B2C_MAIL' AS `need_code`
            UNION ALL SELECT 'SEND_P2P_POST'
            UNION ALL SELECT 'RECIP_POST'
            UNION ALL SELECT 'RECIP_LOCKER'
        ) need
        JOIN (
            SELECT
                f.`facility_id`,
                f.`territory_id` AS `facility_territory_id`,
                ft.`facility_type_name`,
                CASE WHEN locker_facility.`facility_id` IS NULL THEN 0 ELSE 1 END AS `locker_capable_flag`,
                CASE
                    WHEN fzg.`latitude` IS NOT NULL
                     AND fzg.`longitude` IS NOT NULL
                    THEN 1
                    ELSE 0
                END AS `has_geo`,
                CASE
                    WHEN fzg.`latitude` IS NOT NULL
                     AND fzg.`longitude` IS NOT NULL
                    THEN fzg.`latitude`
                    ELSE NULL
                END AS `facility_latitude`,
                CASE
                    WHEN fzg.`latitude` IS NOT NULL
                     AND fzg.`longitude` IS NOT NULL
                    THEN fzg.`longitude`
                    ELSE NULL
                END AS `facility_longitude`,
                CASE
                    WHEN fzg.`latitude` IS NOT NULL
                     AND fzg.`longitude` IS NOT NULL
                    THEN 0.00
                    ELSE 999999.00
                END AS `distance_miles`
            FROM `facility` f
            JOIN `facility_type` ft
                ON ft.`facility_type_id` = f.`facility_type_id`
            LEFT JOIN `territory` ft_t
                ON ft_t.`territory_id` = f.`territory_id`
            LEFT JOIN `zip_geo` fzg
                ON fzg.`zip_code` = LEFT(TRIM(ft_t.`zip_code`), 5)
            LEFT JOIN (
                SELECT DISTINCT ll.`facility_id`
                FROM `lockerlocations` ll
                JOIN `smartlocker` sl
                    ON sl.`locker_location_id` = ll.`locker_location_id`
            ) locker_facility
                ON locker_facility.`facility_id` = f.`facility_id`
            WHERE ft.`facility_type_name` IN ('Post Office', 'Mail Processing')
        ) candidate_base
            ON (
                (need.`need_code` = 'SEND_B2C_MAIL' AND candidate_base.`facility_type_name` = 'Mail Processing')
                OR (need.`need_code` = 'SEND_P2P_POST' AND candidate_base.`facility_type_name` = 'Post Office')
                OR (need.`need_code` = 'RECIP_POST' AND candidate_base.`facility_type_name` = 'Post Office')
                OR (need.`need_code` = 'RECIP_LOCKER' AND candidate_base.`facility_type_name` = 'Post Office' AND candidate_base.`locker_capable_flag` = 1)
            )
    ) ranked
    WHERE ranked.`candidate_rank` <= 3;

    DELETE FROM `shipping_cost_calculation_stage`
    WHERE `batch_id` = v_batch_id;

    INSERT INTO `shipping_cost_calculation_stage` (
        `batch_id`,
        `package_id`,
        `package_received_date`,
        `package_created_at`,
        `package_updated_at`,
        `service_type_id`,
        `service_type_name`,
        `package_flow_type_id`,
        `package_flow_type_name`,
        `route_plan_origin_facility_id`,
        `route_plan_origin_facility_type_name`,
        `route_plan_destination_facility_id`,
        `route_plan_destination_facility_type_name`,
        `origin_facility_id`,
        `destination_facility_id`,
        `origin_facility_source`,
        `destination_facility_source`,
        `distance_source`,
        `route_resolution_status`,
        `route_resolution_message`,
        `route_plan_valid`,
        `route_plan_validation_message`,
        `sender_territory_id`,
        `recipient_territory_id`,
        `sender_zip5`,
        `recipient_zip5`,
        `sender_customer_id`,
        `sender_business_id`,
        `recipient_customer_id`,
        `sender_customer_preferred_facility_id`,
        `sender_business_preferred_facility_id`,
        `recipient_preferred_facility_id`,
        `sender_business_territory_id`,
        `sender_business_zip5`,
        `distance_miles`,
        `weight_oz`,
        `length_in`,
        `width_in`,
        `height_in`,
        `calculation_status`,
        `calculation_message`
    )
    SELECT
        v_batch_id,
        p.`package_id`,
        p.`received_date`,
        p.`created_at`,
        p.`updated_at`,
        p.`service_type_id`,
        st.`service_type_name`,
        p.`package_flow_type_id`,
        pft.`package_flow_type_name`,
        prp.`planned_origin_facility_id`,
        oft.`facility_type_name`,
        prp.`planned_destination_facility_id`,
        dft.`facility_type_name`,
        NULL,
        NULL,
        NULL,
        NULL,
        CASE
            WHEN sd.`estimated_delivery_distance` IS NOT NULL
             AND sd.`estimated_delivery_distance` > 0
            THEN 'SHIPPINGDETAILS_ESTIMATED_DISTANCE'
            ELSE NULL
        END,
        NULL,
        NULL,
        0,
        NULL,
        sd.`sender_territory_id`,
        sd.`recipient_territory_id`,
        LEFT(TRIM(sender_t.`zip_code`), 5),
        LEFT(TRIM(recipient_t.`zip_code`), 5),
        p.`sender_customer_id`,
        p.`sender_business_id`,
        p.`recipient_customer_id`,
        scust.`preferred_facility_id`,
        sbiz.`preferred_facility_id`,
        rcust.`preferred_facility_id`,
        sbiz.`territory_id`,
        LEFT(TRIM(sbiz_t.`zip_code`), 5),
        CASE
            WHEN sd.`estimated_delivery_distance` IS NOT NULL
             AND sd.`estimated_delivery_distance` > 0
            THEN ROUND(sd.`estimated_delivery_distance`, 2)
            ELSE NULL
        END,
        p.`weight_oz`,
        p.`length_in`,
        p.`width_in`,
        p.`height_in`,
        'STAGED',
        'Staged for shipping_cost backfill.'
    FROM `package` p
    LEFT JOIN `shipping_cost` existing_sc
        ON existing_sc.`package_id` = p.`package_id`
    LEFT JOIN `shippingdetails` sd
        ON sd.`package_id` = p.`package_id`
    LEFT JOIN `package_route_plan` prp
        ON prp.`package_id` = p.`package_id`
    LEFT JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    LEFT JOIN `package_flow_type` pft
        ON pft.`package_flow_type_id` = p.`package_flow_type_id`
    LEFT JOIN `facility` ofac
        ON ofac.`facility_id` = prp.`planned_origin_facility_id`
    LEFT JOIN `facility_type` oft
        ON oft.`facility_type_id` = ofac.`facility_type_id`
    LEFT JOIN `facility` dfac
        ON dfac.`facility_id` = prp.`planned_destination_facility_id`
    LEFT JOIN `facility_type` dft
        ON dft.`facility_type_id` = dfac.`facility_type_id`
    LEFT JOIN `customer` scust
        ON scust.`customer_id` = p.`sender_customer_id`
    LEFT JOIN `business` sbiz
        ON sbiz.`business_id` = p.`sender_business_id`
    LEFT JOIN `customer` rcust
        ON rcust.`customer_id` = p.`recipient_customer_id`
    LEFT JOIN `territory` sender_t
        ON sender_t.`territory_id` = sd.`sender_territory_id`
    LEFT JOIN `territory` recipient_t
        ON recipient_t.`territory_id` = sd.`recipient_territory_id`
    LEFT JOIN `territory` sbiz_t
        ON sbiz_t.`territory_id` = sbiz.`territory_id`
    WHERE (p_after_package_id IS NULL OR p.`package_id` > p_after_package_id)
      AND (p_replace_existing = 1 OR existing_sc.`package_id` IS NULL)
    ORDER BY p.`package_id`
    LIMIT v_effective_batch_size;

    SELECT COUNT(*), MAX(`package_id`)
    INTO v_staged_count, v_max_staged_package_id
    FROM `shipping_cost_calculation_stage`
    WHERE `batch_id` = v_batch_id;

    SET v_next_after_package_id = v_max_staged_package_id;

    IF v_staged_count = 0 THEN
        UPDATE `shipping_cost_backfill_batch`
        SET `completed_at` = CURRENT_TIMESTAMP,
            `batch_status` = 'COMPLETED',
            `staged_count` = 0,
            `merged_count` = 0,
            `error_count` = 0,
            `loss_count` = 0,
            `max_staged_package_id` = NULL,
            `next_after_package_id` = NULL,
            `message` = 'No eligible packages found for this batch.'
        WHERE `batch_id` = v_batch_id;

        COMMIT;

        SELECT
            b.*,
            HEX(b.`max_staged_package_id`) AS `max_staged_package_id_hex`,
            HEX(b.`next_after_package_id`) AS `next_after_package_id_hex`
        FROM `shipping_cost_backfill_batch` b
        WHERE b.`batch_id` = v_batch_id;
    ELSE
        UPDATE `shipping_cost_calculation_stage` s
        LEFT JOIN `facility` route_origin
            ON route_origin.`facility_id` = s.`route_plan_origin_facility_id`
        LEFT JOIN `territory` route_origin_t
            ON route_origin_t.`territory_id` = route_origin.`territory_id`
        LEFT JOIN `zip_geo` route_origin_zg
            ON route_origin_zg.`zip_code` = LEFT(TRIM(route_origin_t.`zip_code`), 5)
        LEFT JOIN `facility` route_destination
            ON route_destination.`facility_id` = s.`route_plan_destination_facility_id`
        LEFT JOIN `territory` route_destination_t
            ON route_destination_t.`territory_id` = route_destination.`territory_id`
        LEFT JOIN `zip_geo` route_destination_zg
            ON route_destination_zg.`zip_code` = LEFT(TRIM(route_destination_t.`zip_code`), 5)
        SET s.`route_plan_valid` = CASE
                WHEN s.`route_plan_origin_facility_id` IS NOT NULL
                 AND s.`route_plan_destination_facility_id` IS NOT NULL
                 AND s.`route_plan_origin_facility_id` <> s.`route_plan_destination_facility_id`
                 AND (
                     (s.`package_flow_type_name` = 'B2C' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Mail Processing')
                     OR (s.`package_flow_type_name` = 'P2P' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Post Office')
                 )
                 AND COALESCE(s.`route_plan_destination_facility_type_name`, '') = 'Post Office'
                 AND (
                     s.`distance_source` = 'SHIPPINGDETAILS_ESTIMATED_DISTANCE'
                     OR (
                         route_origin_zg.`latitude` IS NOT NULL
                         AND route_origin_zg.`longitude` IS NOT NULL
                         AND route_destination_zg.`latitude` IS NOT NULL
                         AND route_destination_zg.`longitude` IS NOT NULL
                     )
                 )
                THEN 1
                ELSE 0
            END,
            s.`route_plan_validation_message` = CASE
                WHEN s.`route_plan_origin_facility_id` IS NULL THEN 'Missing planned origin facility.'
                WHEN s.`route_plan_destination_facility_id` IS NULL THEN 'Missing planned destination facility.'
                WHEN s.`route_plan_origin_facility_id` = s.`route_plan_destination_facility_id` THEN 'Planned origin and destination cannot be the same.'
                WHEN s.`package_flow_type_name` = 'B2C'
                 AND COALESCE(s.`route_plan_origin_facility_type_name`, '') <> 'Mail Processing' THEN 'B2C planned origin must be Mail Processing.'
                WHEN s.`package_flow_type_name` = 'P2P'
                 AND COALESCE(s.`route_plan_origin_facility_type_name`, '') <> 'Post Office' THEN 'P2P planned origin must be Post Office.'
                WHEN COALESCE(s.`route_plan_destination_facility_type_name`, '') <> 'Post Office' THEN 'Planned destination must be Post Office.'
                WHEN s.`distance_source` <> 'SHIPPINGDETAILS_ESTIMATED_DISTANCE'
                 AND (
                     route_origin_zg.`latitude` IS NULL
                     OR route_origin_zg.`longitude` IS NULL
                     OR route_destination_zg.`latitude` IS NULL
                     OR route_destination_zg.`longitude` IS NULL
                 ) THEN 'Planned facilities lack usable geography.'
                ELSE 'Validated route plan.'
            END,
            s.`origin_facility_id` = CASE
                WHEN s.`route_plan_origin_facility_id` IS NOT NULL
                 AND s.`route_plan_destination_facility_id` IS NOT NULL
                 AND s.`route_plan_origin_facility_id` <> s.`route_plan_destination_facility_id`
                 AND (
                     (s.`package_flow_type_name` = 'B2C' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Mail Processing')
                     OR (s.`package_flow_type_name` = 'P2P' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Post Office')
                 )
                 AND COALESCE(s.`route_plan_destination_facility_type_name`, '') = 'Post Office'
                 AND (
                     s.`distance_source` = 'SHIPPINGDETAILS_ESTIMATED_DISTANCE'
                     OR (
                         route_origin_zg.`latitude` IS NOT NULL
                         AND route_origin_zg.`longitude` IS NOT NULL
                         AND route_destination_zg.`latitude` IS NOT NULL
                         AND route_destination_zg.`longitude` IS NOT NULL
                     )
                 )
                THEN s.`route_plan_origin_facility_id`
                ELSE NULL
            END,
            s.`destination_facility_id` = CASE
                WHEN s.`route_plan_origin_facility_id` IS NOT NULL
                 AND s.`route_plan_destination_facility_id` IS NOT NULL
                 AND s.`route_plan_origin_facility_id` <> s.`route_plan_destination_facility_id`
                 AND (
                     (s.`package_flow_type_name` = 'B2C' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Mail Processing')
                     OR (s.`package_flow_type_name` = 'P2P' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Post Office')
                 )
                 AND COALESCE(s.`route_plan_destination_facility_type_name`, '') = 'Post Office'
                 AND (
                     s.`distance_source` = 'SHIPPINGDETAILS_ESTIMATED_DISTANCE'
                     OR (
                         route_origin_zg.`latitude` IS NOT NULL
                         AND route_origin_zg.`longitude` IS NOT NULL
                         AND route_destination_zg.`latitude` IS NOT NULL
                         AND route_destination_zg.`longitude` IS NOT NULL
                     )
                 )
                THEN s.`route_plan_destination_facility_id`
                ELSE NULL
            END,
            s.`origin_facility_source` = CASE
                WHEN s.`route_plan_origin_facility_id` IS NOT NULL
                 AND s.`route_plan_destination_facility_id` IS NOT NULL
                 AND s.`route_plan_origin_facility_id` <> s.`route_plan_destination_facility_id`
                 AND (
                     (s.`package_flow_type_name` = 'B2C' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Mail Processing')
                     OR (s.`package_flow_type_name` = 'P2P' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Post Office')
                 )
                 AND COALESCE(s.`route_plan_destination_facility_type_name`, '') = 'Post Office'
                 AND (
                     s.`distance_source` = 'SHIPPINGDETAILS_ESTIMATED_DISTANCE'
                     OR (
                         route_origin_zg.`latitude` IS NOT NULL
                         AND route_origin_zg.`longitude` IS NOT NULL
                         AND route_destination_zg.`latitude` IS NOT NULL
                         AND route_destination_zg.`longitude` IS NOT NULL
                     )
                 )
                THEN 'PACKAGE_ROUTE_PLAN'
                ELSE NULL
            END,
            s.`destination_facility_source` = CASE
                WHEN s.`route_plan_origin_facility_id` IS NOT NULL
                 AND s.`route_plan_destination_facility_id` IS NOT NULL
                 AND s.`route_plan_origin_facility_id` <> s.`route_plan_destination_facility_id`
                 AND (
                     (s.`package_flow_type_name` = 'B2C' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Mail Processing')
                     OR (s.`package_flow_type_name` = 'P2P' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Post Office')
                 )
                 AND COALESCE(s.`route_plan_destination_facility_type_name`, '') = 'Post Office'
                 AND (
                     s.`distance_source` = 'SHIPPINGDETAILS_ESTIMATED_DISTANCE'
                     OR (
                         route_origin_zg.`latitude` IS NOT NULL
                         AND route_origin_zg.`longitude` IS NOT NULL
                         AND route_destination_zg.`latitude` IS NOT NULL
                         AND route_destination_zg.`longitude` IS NOT NULL
                     )
                 )
                THEN 'PACKAGE_ROUTE_PLAN'
                ELSE NULL
            END,
            s.`route_resolution_status` = CASE
                WHEN s.`route_plan_origin_facility_id` IS NOT NULL
                 AND s.`route_plan_destination_facility_id` IS NOT NULL
                 AND s.`route_plan_origin_facility_id` <> s.`route_plan_destination_facility_id`
                 AND (
                     (s.`package_flow_type_name` = 'B2C' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Mail Processing')
                     OR (s.`package_flow_type_name` = 'P2P' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Post Office')
                 )
                 AND COALESCE(s.`route_plan_destination_facility_type_name`, '') = 'Post Office'
                 AND (
                     s.`distance_source` = 'SHIPPINGDETAILS_ESTIMATED_DISTANCE'
                     OR (
                         route_origin_zg.`latitude` IS NOT NULL
                         AND route_origin_zg.`longitude` IS NOT NULL
                         AND route_destination_zg.`latitude` IS NOT NULL
                         AND route_destination_zg.`longitude` IS NOT NULL
                     )
                 )
                THEN 'ROUTE_PLAN_VALID'
                ELSE NULL
            END,
            s.`route_resolution_message` = CASE
                WHEN s.`route_plan_origin_facility_id` IS NOT NULL
                 AND s.`route_plan_destination_facility_id` IS NOT NULL
                 AND s.`route_plan_origin_facility_id` <> s.`route_plan_destination_facility_id`
                 AND (
                     (s.`package_flow_type_name` = 'B2C' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Mail Processing')
                     OR (s.`package_flow_type_name` = 'P2P' AND COALESCE(s.`route_plan_origin_facility_type_name`, '') = 'Post Office')
                 )
                 AND COALESCE(s.`route_plan_destination_facility_type_name`, '') = 'Post Office'
                 AND (
                     s.`distance_source` = 'SHIPPINGDETAILS_ESTIMATED_DISTANCE'
                     OR (
                         route_origin_zg.`latitude` IS NOT NULL
                         AND route_origin_zg.`longitude` IS NOT NULL
                         AND route_destination_zg.`latitude` IS NOT NULL
                         AND route_destination_zg.`longitude` IS NOT NULL
                     )
                 )
                THEN 'Validated package_route_plan used.'
                ELSE NULL
            END
        WHERE s.`batch_id` = v_batch_id;

        UPDATE `shipping_cost_calculation_stage` s
        JOIN `facility` pf
            ON pf.`facility_id` = s.`sender_business_preferred_facility_id`
        JOIN `facility_type` pft
            ON pft.`facility_type_id` = pf.`facility_type_id`
        SET s.`origin_facility_id` = pf.`facility_id`,
            s.`origin_facility_source` = 'SENDER_BUSINESS_PREFERRED_FACILITY'
        WHERE s.`batch_id` = v_batch_id
          AND s.`origin_facility_id` IS NULL
          AND s.`package_flow_type_name` = 'B2C'
          AND pft.`facility_type_name` = 'Mail Processing';

        UPDATE `shipping_cost_calculation_stage` s
        JOIN `shipping_cost_nearest_facility_cache` cache
            ON cache.`need_code` = 'SEND_B2C_MAIL'
           AND cache.`territory_id` = COALESCE(s.`sender_territory_id`, s.`sender_business_territory_id`)
           AND cache.`zip5` = COALESCE(s.`sender_zip5`, s.`sender_business_zip5`)
           AND cache.`candidate_rank` = 1
        SET s.`origin_facility_id` = cache.`facility_id`,
            s.`origin_facility_source` = 'CACHE_SEND_B2C_MAIL'
        WHERE s.`batch_id` = v_batch_id
          AND s.`origin_facility_id` IS NULL
          AND s.`package_flow_type_name` = 'B2C';

        UPDATE `shipping_cost_calculation_stage` s
        JOIN `facility` pf
            ON pf.`facility_id` = s.`sender_customer_preferred_facility_id`
        JOIN `facility_type` pft
            ON pft.`facility_type_id` = pf.`facility_type_id`
        SET s.`origin_facility_id` = pf.`facility_id`,
            s.`origin_facility_source` = 'SENDER_CUSTOMER_PREFERRED_FACILITY'
        WHERE s.`batch_id` = v_batch_id
          AND s.`origin_facility_id` IS NULL
          AND s.`package_flow_type_name` = 'P2P'
          AND pft.`facility_type_name` = 'Post Office';

        UPDATE `shipping_cost_calculation_stage` s
        JOIN `shipping_cost_nearest_facility_cache` cache
            ON cache.`need_code` = 'SEND_P2P_POST'
           AND cache.`territory_id` = s.`sender_territory_id`
           AND cache.`zip5` = s.`sender_zip5`
           AND cache.`candidate_rank` = 1
        SET s.`origin_facility_id` = cache.`facility_id`,
            s.`origin_facility_source` = 'CACHE_SEND_P2P_POST'
        WHERE s.`batch_id` = v_batch_id
          AND s.`origin_facility_id` IS NULL
          AND s.`package_flow_type_name` = 'P2P';

        UPDATE `shipping_cost_calculation_stage` s
        JOIN `facility` pf
            ON pf.`facility_id` = s.`recipient_preferred_facility_id`
        JOIN `facility_type` pft
            ON pft.`facility_type_id` = pf.`facility_type_id`
        LEFT JOIN (
            SELECT DISTINCT ll.`facility_id`
            FROM `lockerlocations` ll
            JOIN `smartlocker` sl
                ON sl.`locker_location_id` = ll.`locker_location_id`
        ) locker_facility
            ON locker_facility.`facility_id` = pf.`facility_id`
        SET s.`destination_facility_id` = pf.`facility_id`,
            s.`destination_facility_source` = 'RECIPIENT_PREFERRED_LOCKER_FACILITY'
        WHERE s.`batch_id` = v_batch_id
          AND s.`destination_facility_id` IS NULL
          AND s.`service_type_name` = 'SmartLocker'
          AND pft.`facility_type_name` = 'Post Office'
          AND locker_facility.`facility_id` IS NOT NULL;

        UPDATE `shipping_cost_calculation_stage` s
        JOIN `shipping_cost_nearest_facility_cache` cache
            ON cache.`need_code` = 'RECIP_LOCKER'
           AND cache.`territory_id` = s.`recipient_territory_id`
           AND cache.`zip5` = s.`recipient_zip5`
           AND cache.`candidate_rank` = 1
        SET s.`destination_facility_id` = cache.`facility_id`,
            s.`destination_facility_source` = 'CACHE_RECIP_LOCKER'
        WHERE s.`batch_id` = v_batch_id
          AND s.`destination_facility_id` IS NULL
          AND s.`service_type_name` = 'SmartLocker';

        UPDATE `shipping_cost_calculation_stage` s
        JOIN `facility` pf
            ON pf.`facility_id` = s.`recipient_preferred_facility_id`
        JOIN `facility_type` pft
            ON pft.`facility_type_id` = pf.`facility_type_id`
        SET s.`destination_facility_id` = pf.`facility_id`,
            s.`destination_facility_source` = CASE
                WHEN s.`service_type_name` = 'SmartLocker' THEN 'RECIPIENT_PREFERRED_POST_OFFICE_FALLBACK'
                ELSE 'RECIPIENT_PREFERRED_POST_OFFICE'
            END
        WHERE s.`batch_id` = v_batch_id
          AND s.`destination_facility_id` IS NULL
          AND pft.`facility_type_name` = 'Post Office';

        UPDATE `shipping_cost_calculation_stage` s
        JOIN `shipping_cost_nearest_facility_cache` cache
            ON cache.`need_code` = 'RECIP_POST'
           AND cache.`territory_id` = s.`recipient_territory_id`
           AND cache.`zip5` = s.`recipient_zip5`
           AND cache.`candidate_rank` = 1
        SET s.`destination_facility_id` = cache.`facility_id`,
            s.`destination_facility_source` = CASE
                WHEN s.`service_type_name` = 'SmartLocker' THEN 'CACHE_RECIP_POST_FALLBACK'
                ELSE 'CACHE_RECIP_POST'
            END
        WHERE s.`batch_id` = v_batch_id
          AND s.`destination_facility_id` IS NULL
          AND s.`service_type_name` IN ('Delivery', 'Pickup', 'SmartLocker');

        UPDATE `shipping_cost_calculation_stage` s
        SET s.`route_resolution_status` = CASE
                WHEN s.`route_plan_valid` = 1 THEN 'ROUTE_PLAN_VALID'
                WHEN s.`origin_facility_id` IS NOT NULL
                 AND s.`destination_facility_id` IS NOT NULL
                 AND s.`route_plan_origin_facility_id` IS NOT NULL
                 AND s.`route_plan_destination_facility_id` IS NOT NULL
                THEN 'ROUTE_PLAN_INVALID_FALLBACK_USED'
                WHEN s.`origin_facility_id` IS NOT NULL
                 AND s.`destination_facility_id` IS NOT NULL
                THEN 'ROUTE_PLAN_MISSING_FALLBACK_USED'
                ELSE 'ROUTE_UNRESOLVED_ERROR'
            END,
            s.`route_resolution_message` = CASE
                WHEN s.`route_plan_valid` = 1 THEN 'Validated route plan used.'
                WHEN s.`origin_facility_id` IS NOT NULL
                 AND s.`destination_facility_id` IS NOT NULL
                 AND s.`route_plan_origin_facility_id` IS NOT NULL
                 AND s.`route_plan_destination_facility_id` IS NOT NULL
                THEN CONCAT(
                    'Fallback used after invalid route plan: ',
                    COALESCE(s.`route_plan_validation_message`, 'Invalid route plan.')
                )
                WHEN s.`origin_facility_id` IS NOT NULL
                 AND s.`destination_facility_id` IS NOT NULL
                THEN 'Fallback facilities resolved without a valid route plan.'
                WHEN s.`origin_facility_id` IS NULL
                 AND s.`destination_facility_id` IS NULL
                THEN 'Unable to resolve origin or destination facility.'
                WHEN s.`origin_facility_id` IS NULL THEN 'Unable to resolve origin facility.'
                ELSE 'Unable to resolve destination facility.'
            END
        WHERE s.`batch_id` = v_batch_id;

        UPDATE `shipping_cost_calculation_stage` s
        LEFT JOIN `facility` origin_facility
            ON origin_facility.`facility_id` = s.`origin_facility_id`
        LEFT JOIN `territory` origin_t
            ON origin_t.`territory_id` = origin_facility.`territory_id`
        LEFT JOIN `zip_geo` origin_zg
            ON origin_zg.`zip_code` = LEFT(TRIM(origin_t.`zip_code`), 5)
        LEFT JOIN `facility` destination_facility
            ON destination_facility.`facility_id` = s.`destination_facility_id`
        LEFT JOIN `territory` destination_t
            ON destination_t.`territory_id` = destination_facility.`territory_id`
        LEFT JOIN `zip_geo` destination_zg
            ON destination_zg.`zip_code` = LEFT(TRIM(destination_t.`zip_code`), 5)
        SET s.`distance_miles` = CASE
                WHEN s.`distance_source` = 'SHIPPINGDETAILS_ESTIMATED_DISTANCE' THEN s.`distance_miles`
                WHEN origin_zg.`latitude` IS NOT NULL
                 AND origin_zg.`longitude` IS NOT NULL
                 AND destination_zg.`latitude` IS NOT NULL
                 AND destination_zg.`longitude` IS NOT NULL
                THEN ROUND(
                    ST_Distance_Sphere(
                        POINT(origin_zg.`longitude`, origin_zg.`latitude`),
                        POINT(destination_zg.`longitude`, destination_zg.`latitude`)
                    ) / 1609.344,
                    2
                )
                ELSE s.`distance_miles`
            END,
            s.`distance_source` = CASE
                WHEN s.`distance_source` = 'SHIPPINGDETAILS_ESTIMATED_DISTANCE' THEN s.`distance_source`
                WHEN origin_zg.`latitude` IS NOT NULL
                 AND origin_zg.`longitude` IS NOT NULL
                 AND destination_zg.`latitude` IS NOT NULL
                 AND destination_zg.`longitude` IS NOT NULL
                THEN 'FACILITY_GEOGRAPHY'
                ELSE 'UNRESOLVED'
            END
        WHERE s.`batch_id` = v_batch_id;

        UPDATE `shipping_cost_calculation_stage` s
        SET s.`volume_cubic_in` = CASE
                WHEN s.`length_in` IS NOT NULL
                 AND s.`width_in` IS NOT NULL
                 AND s.`height_in` IS NOT NULL
                THEN ROUND(s.`length_in` * s.`width_in` * s.`height_in`, 2)
                ELSE NULL
            END,
            s.`longest_dimension_in` = CASE
                WHEN s.`length_in` IS NOT NULL
                 AND s.`width_in` IS NOT NULL
                 AND s.`height_in` IS NOT NULL
                THEN GREATEST(s.`length_in`, s.`width_in`, s.`height_in`)
                ELSE NULL
            END,
            s.`shortest_dimension_in` = CASE
                WHEN s.`length_in` IS NOT NULL
                 AND s.`width_in` IS NOT NULL
                 AND s.`height_in` IS NOT NULL
                THEN LEAST(s.`length_in`, s.`width_in`, s.`height_in`)
                ELSE NULL
            END,
            s.`loss_random_value` = MOD(CRC32(CONCAT(HEX(s.`package_id`), ':shipping-loss-v1')), 10000) / 10000.0,
            s.`markup_random_value` = MOD(CRC32(CONCAT(HEX(s.`package_id`), ':profit-markup-v1')), 2000) / 10000.0,
            s.`loss_discount_random_value` = MOD(CRC32(CONCAT(HEX(s.`package_id`), ':loss-discount-v1')), 2400) / 10000.0
        WHERE s.`batch_id` = v_batch_id;

        UPDATE `shipping_cost_calculation_stage` s
        SET s.`is_awkward_package` = CASE
                WHEN s.`shortest_dimension_in` IS NOT NULL
                 AND s.`shortest_dimension_in` > 0
                 AND s.`longest_dimension_in` / s.`shortest_dimension_in` >= 4.0
                THEN 1
                ELSE 0
            END
        WHERE s.`batch_id` = v_batch_id;

        UPDATE `shipping_cost_calculation_stage` s
        SET s.`calculation_status` = 'ERROR',
            s.`calculation_message` = CASE
                WHEN s.`weight_oz` IS NULL OR s.`weight_oz` <= 0 THEN 'Missing package weight.'
                WHEN s.`length_in` IS NULL OR s.`length_in` <= 0
                  OR s.`width_in` IS NULL OR s.`width_in` <= 0
                  OR s.`height_in` IS NULL OR s.`height_in` <= 0 THEN 'Missing package dimensions.'
                WHEN s.`route_resolution_status` = 'ROUTE_UNRESOLVED_ERROR' THEN COALESCE(s.`route_resolution_message`, 'Route could not be resolved.')
                WHEN s.`origin_facility_id` IS NULL THEN 'Missing origin facility.'
                WHEN s.`destination_facility_id` IS NULL THEN 'Missing destination facility.'
                WHEN s.`distance_miles` IS NULL THEN 'Unable to resolve distance.'
                WHEN s.`distance_miles` <= 0 THEN 'Nonpositive distance.'
                WHEN s.`distance_source` = 'UNRESOLVED' THEN 'Distance source unresolved.'
                WHEN s.`service_type_name` IS NULL THEN 'Missing service type.'
                WHEN s.`package_flow_type_name` IS NULL THEN 'Missing package flow type.'
                ELSE s.`calculation_message`
            END
        WHERE s.`batch_id` = v_batch_id
          AND (
              s.`weight_oz` IS NULL OR s.`weight_oz` <= 0
              OR s.`length_in` IS NULL OR s.`length_in` <= 0
              OR s.`width_in` IS NULL OR s.`width_in` <= 0
              OR s.`height_in` IS NULL OR s.`height_in` <= 0
              OR s.`origin_facility_id` IS NULL
              OR s.`destination_facility_id` IS NULL
              OR s.`distance_miles` IS NULL
              OR s.`distance_miles` <= 0
              OR s.`distance_source` = 'UNRESOLVED'
              OR s.`service_type_name` IS NULL
              OR s.`package_flow_type_name` IS NULL
              OR s.`route_resolution_status` = 'ROUTE_UNRESOLVED_ERROR'
          );

        UPDATE `shipping_cost_calculation_stage` s
        SET s.`material_cost` = ROUND(
                0.75
                + (s.`volume_cubic_in` * 0.0008)
                + (s.`weight_oz` * 0.015)
                + CASE WHEN s.`is_awkward_package` = 1 THEN 1.25 ELSE 0.00 END,
                2
            ),
            s.`transportation_cost` = ROUND(
                1.50
                + (s.`distance_miles` * 0.035)
                + ((s.`weight_oz` / 16.0) * 0.12)
                + CASE
                    WHEN s.`service_type_name` = 'Delivery' THEN 1.50
                    WHEN s.`service_type_name` = 'Pickup' THEN 0.40
                    WHEN s.`service_type_name` = 'SmartLocker' THEN 0.75
                    ELSE 0.75
                  END,
                2
            )
        WHERE s.`batch_id` = v_batch_id
          AND s.`calculation_status` = 'STAGED';

        UPDATE `shipping_cost_calculation_stage` s
        SET s.`internal_cost` = ROUND(COALESCE(s.`material_cost`, 0.00) + COALESCE(s.`transportation_cost`, 0.00), 2),
            s.`loss_score` = GREATEST(
                0.005,
                LEAST(
                    0.20,
                    0.01
                    + CASE WHEN s.`distance_miles` > 250 THEN 0.08 ELSE 0.00 END
                    + CASE WHEN s.`volume_cubic_in` > 8000 THEN 0.06 ELSE 0.00 END
                    + CASE WHEN s.`is_awkward_package` = 1 THEN 0.05 ELSE 0.00 END
                    + CASE WHEN s.`service_type_name` = 'Delivery' THEN 0.04 ELSE 0.00 END
                    + CASE WHEN s.`package_flow_type_name` = 'B2C' THEN 0.04 ELSE 0.00 END
                    - CASE WHEN s.`service_type_name` = 'Pickup' THEN 0.03 ELSE 0.00 END
                    - CASE WHEN s.`service_type_name` = 'SmartLocker' THEN 0.02 ELSE 0.00 END
                )
            )
        WHERE s.`batch_id` = v_batch_id
          AND s.`calculation_status` = 'STAGED';

        UPDATE `shipping_cost_calculation_stage` s
        SET s.`is_shipping_loss` = CASE
                WHEN s.`loss_random_value` < s.`loss_score` THEN 1
                ELSE 0
            END
        WHERE s.`batch_id` = v_batch_id
          AND s.`calculation_status` = 'STAGED';

        UPDATE `shipping_cost_calculation_stage` s
        SET s.`loss_reason` = CASE
                WHEN s.`is_shipping_loss` = 1 THEN NULLIF(
                    CONCAT_WS(
                        ', ',
                        CASE WHEN s.`distance_miles` > 250 THEN 'Long distance' END,
                        CASE WHEN s.`volume_cubic_in` > 8000 THEN 'Oversized package' END,
                        CASE WHEN s.`is_awkward_package` = 1 THEN 'Awkward dimensions' END,
                        CASE
                            WHEN s.`package_flow_type_name` = 'B2C'
                             AND s.`service_type_name` = 'Delivery'
                            THEN 'B2C discounted delivery'
                        END,
                        CASE
                            WHEN s.`service_type_name` = 'Delivery'
                             AND s.`package_flow_type_name` <> 'B2C'
                            THEN 'High handling cost'
                        END,
                        CASE
                            WHEN s.`internal_cost` >= 20.00
                             AND NOT (
                                 s.`distance_miles` > 250
                                 OR s.`volume_cubic_in` > 8000
                                 OR s.`is_awkward_package` = 1
                                 OR (s.`package_flow_type_name` = 'B2C' AND s.`service_type_name` = 'Delivery')
                                 OR s.`service_type_name` = 'Delivery'
                             )
                            THEN 'High handling cost'
                        END
                    ),
                    ''
                )
                ELSE NULL
            END
        WHERE s.`batch_id` = v_batch_id
          AND s.`calculation_status` = 'STAGED';

        UPDATE `shipping_cost_calculation_stage` s
        SET s.`actual_shipping_charge` = CASE
                WHEN s.`is_shipping_loss` = 1 THEN ROUND(
                    GREATEST(
                        0.50,
                        LEAST(
                            s.`internal_cost` - 0.01,
                            s.`internal_cost` * (0.75 + s.`loss_discount_random_value`)
                        )
                    ),
                    2
                )
                ELSE ROUND(
                    GREATEST(
                        s.`internal_cost` + 1.00,
                        s.`internal_cost` * (1.15 + s.`markup_random_value`)
                    ),
                    2
                )
            END
        WHERE s.`batch_id` = v_batch_id
          AND s.`calculation_status` = 'STAGED';

        UPDATE `shipping_cost_calculation_stage` s
        SET s.`shipping_margin` = ROUND(s.`actual_shipping_charge` - s.`internal_cost`, 2),
            s.`calculation_status` = 'READY',
            s.`calculation_message` = 'Ready to merge into shipping_cost.'
        WHERE s.`batch_id` = v_batch_id
          AND s.`calculation_status` = 'STAGED'
          AND s.`material_cost` IS NOT NULL
          AND s.`transportation_cost` IS NOT NULL
          AND s.`internal_cost` IS NOT NULL
          AND s.`actual_shipping_charge` IS NOT NULL;

        UPDATE `shipping_cost_calculation_stage` s
        SET s.`calculation_status` = 'ERROR',
            s.`calculation_message` = 'Unexpected incomplete calculation state.'
        WHERE s.`batch_id` = v_batch_id
          AND s.`calculation_status` = 'STAGED';

        IF p_replace_existing = 1 THEN
            INSERT INTO `shipping_cost` (
                `package_id`,
                `actual_shipping_charge`,
                `material_cost`,
                `transportation_cost`,
                `charge_source`,
                `charge_recorded_at`
            )
            SELECT
                s.`package_id`,
                s.`actual_shipping_charge`,
                s.`material_cost`,
                s.`transportation_cost`,
                'pkg_cost_BackfillShippingCosts',
                CURRENT_TIMESTAMP
            FROM `shipping_cost_calculation_stage` s
            WHERE s.`batch_id` = v_batch_id
              AND s.`calculation_status` = 'READY'
            ON DUPLICATE KEY UPDATE
                `actual_shipping_charge` = VALUES(`actual_shipping_charge`),
                `material_cost` = VALUES(`material_cost`),
                `transportation_cost` = VALUES(`transportation_cost`),
                `charge_source` = VALUES(`charge_source`),
                `charge_recorded_at` = VALUES(`charge_recorded_at`);

            UPDATE `shipping_cost_calculation_stage` s
            SET s.`calculation_status` = 'MERGED',
                s.`calculation_message` = 'Merged into shipping_cost.'
            WHERE s.`batch_id` = v_batch_id
              AND s.`calculation_status` = 'READY';
        ELSE
            INSERT INTO `shipping_cost` (
                `package_id`,
                `actual_shipping_charge`,
                `material_cost`,
                `transportation_cost`,
                `charge_source`,
                `charge_recorded_at`
            )
            SELECT
                s.`package_id`,
                s.`actual_shipping_charge`,
                s.`material_cost`,
                s.`transportation_cost`,
                'pkg_cost_BackfillShippingCosts',
                CURRENT_TIMESTAMP
            FROM `shipping_cost_calculation_stage` s
            LEFT JOIN `shipping_cost` existing_sc
                ON existing_sc.`package_id` = s.`package_id`
            WHERE s.`batch_id` = v_batch_id
              AND s.`calculation_status` = 'READY'
              AND existing_sc.`package_id` IS NULL;

            UPDATE `shipping_cost_calculation_stage` s
            JOIN `shipping_cost` sc
                ON sc.`package_id` = s.`package_id`
            SET s.`calculation_status` = 'MERGED',
                s.`calculation_message` = 'Merged into shipping_cost.'
            WHERE s.`batch_id` = v_batch_id
              AND s.`calculation_status` = 'READY';
        END IF;

        SELECT COUNT(*)
        INTO v_ready_count
        FROM `shipping_cost_calculation_stage` s
        WHERE s.`batch_id` = v_batch_id
          AND s.`calculation_status` = 'READY';

        SELECT COUNT(*)
        INTO v_error_count
        FROM `shipping_cost_calculation_stage` s
        WHERE s.`batch_id` = v_batch_id
          AND s.`calculation_status` = 'ERROR';

        SELECT COUNT(*)
        INTO v_merged_count
        FROM `shipping_cost_calculation_stage` s
        WHERE s.`batch_id` = v_batch_id
          AND s.`calculation_status` = 'MERGED';

        SELECT COUNT(*)
        INTO v_loss_count
        FROM `shipping_cost_calculation_stage` s
        WHERE s.`batch_id` = v_batch_id
          AND s.`calculation_status` = 'MERGED'
          AND s.`is_shipping_loss` = 1;

        UPDATE `shipping_cost_backfill_batch`
        SET `completed_at` = CURRENT_TIMESTAMP,
            `batch_status` = CASE
                WHEN v_merged_count > 0 AND v_error_count = 0 THEN 'COMPLETED'
                WHEN v_merged_count > 0 AND v_error_count > 0 THEN 'COMPLETED_WITH_ERRORS'
                WHEN v_merged_count = 0 AND v_error_count > 0 THEN 'ERROR'
                ELSE 'COMPLETED'
            END,
            `staged_count` = v_staged_count,
            `merged_count` = v_merged_count,
            `error_count` = v_error_count,
            `loss_count` = v_loss_count,
            `max_staged_package_id` = v_max_staged_package_id,
            `next_after_package_id` = v_next_after_package_id,
            `message` = LEFT(
                CONCAT(
                    'Batch ',
                    v_batch_id,
                    ' staged ',
                    v_staged_count,
                    ' packages, merged ',
                    v_merged_count,
                    ', errors ',
                    v_error_count,
                    ', remaining READY ',
                    v_ready_count,
                    '.'
                ),
                255
            )
        WHERE `batch_id` = v_batch_id;

        COMMIT;

        SELECT
            b.*,
            HEX(b.`max_staged_package_id`) AS `max_staged_package_id_hex`,
            HEX(b.`next_after_package_id`) AS `next_after_package_id_hex`
        FROM `shipping_cost_backfill_batch` b
        WHERE b.`batch_id` = v_batch_id;
    END IF;
END $$

DELIMITER ;

/*
Recommended executions:
CALL `pkg_cost_BackfillShippingCosts`(10000, 0, NULL);
CALL `pkg_cost_BackfillShippingCosts`(10000, 1, NULL);
CALL `pkg_cost_BackfillShippingCosts`(
    10000,
    0,
    UNHEX(REPLACE('xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx', '-', ''))
);
*/

/*
Validation queries for the latest batch.
*/
SELECT
    b.*,
    HEX(b.`max_staged_package_id`) AS `max_staged_package_id_hex`,
    HEX(b.`next_after_package_id`) AS `next_after_package_id_hex`
FROM `shipping_cost_backfill_batch` b
ORDER BY b.`batch_id` DESC
LIMIT 1;

SELECT
    s.`calculation_status`,
    COUNT(*) AS `row_count`
FROM `shipping_cost_calculation_stage` s
WHERE s.`batch_id` = (
    SELECT MAX(b.`batch_id`)
    FROM `shipping_cost_backfill_batch` b
)
GROUP BY s.`calculation_status`
ORDER BY s.`calculation_status`;

SELECT
    COALESCE(s.`route_resolution_status`, 'NULL') AS `route_resolution_status`,
    COUNT(*) AS `row_count`
FROM `shipping_cost_calculation_stage` s
WHERE s.`batch_id` = (
    SELECT MAX(b.`batch_id`)
    FROM `shipping_cost_backfill_batch` b
)
GROUP BY COALESCE(s.`route_resolution_status`, 'NULL')
ORDER BY `row_count` DESC, `route_resolution_status`;

SELECT
    COALESCE(s.`distance_source`, 'NULL') AS `distance_source`,
    COUNT(*) AS `row_count`
FROM `shipping_cost_calculation_stage` s
WHERE s.`batch_id` = (
    SELECT MAX(b.`batch_id`)
    FROM `shipping_cost_backfill_batch` b
)
GROUP BY COALESCE(s.`distance_source`, 'NULL')
ORDER BY `row_count` DESC, `distance_source`;

SELECT
    ROUND(
        100.0 * SUM(CASE WHEN s.`is_shipping_loss` = 1 THEN 1 ELSE 0 END) / NULLIF(COUNT(*), 0),
        2
    ) AS `loss_percentage_latest_batch`
FROM `shipping_cost_calculation_stage` s
WHERE s.`batch_id` = (
    SELECT MAX(b.`batch_id`)
    FROM `shipping_cost_backfill_batch` b
)
  AND s.`calculation_status` = 'MERGED';

SELECT
    s.`service_type_name`,
    s.`package_flow_type_name`,
    COUNT(*) AS `merged_count`,
    SUM(CASE WHEN s.`is_shipping_loss` = 1 THEN 1 ELSE 0 END) AS `loss_count`,
    ROUND(
        100.0 * SUM(CASE WHEN s.`is_shipping_loss` = 1 THEN 1 ELSE 0 END) / NULLIF(COUNT(*), 0),
        2
    ) AS `loss_percentage`
FROM `shipping_cost_calculation_stage` s
WHERE s.`batch_id` = (
    SELECT MAX(b.`batch_id`)
    FROM `shipping_cost_backfill_batch` b
)
  AND s.`calculation_status` = 'MERGED'
GROUP BY
    s.`service_type_name`,
    s.`package_flow_type_name`
ORDER BY
    s.`service_type_name`,
    s.`package_flow_type_name`;

SELECT
    ROUND(AVG(s.`material_cost`), 2) AS `avg_material_cost`,
    ROUND(AVG(s.`transportation_cost`), 2) AS `avg_transportation_cost`,
    ROUND(AVG(s.`actual_shipping_charge`), 2) AS `avg_actual_shipping_charge`,
    ROUND(AVG(s.`shipping_margin`), 2) AS `avg_shipping_margin`
FROM `shipping_cost_calculation_stage` s
WHERE s.`batch_id` = (
    SELECT MAX(b.`batch_id`)
    FROM `shipping_cost_backfill_batch` b
)
  AND s.`calculation_status` = 'MERGED';

SELECT
    COALESCE(s.`loss_reason`, 'Unspecified') AS `loss_reason`,
    COUNT(*) AS `loss_count`
FROM `shipping_cost_calculation_stage` s
WHERE s.`batch_id` = (
    SELECT MAX(b.`batch_id`)
    FROM `shipping_cost_backfill_batch` b
)
  AND s.`calculation_status` = 'MERGED'
  AND s.`is_shipping_loss` = 1
GROUP BY COALESCE(s.`loss_reason`, 'Unspecified')
ORDER BY `loss_count` DESC, `loss_reason`
LIMIT 10;

SELECT
    HEX(s.`package_id`) AS `package_id_hex`,
    s.`service_type_name`,
    s.`package_flow_type_name`,
    s.`origin_facility_source`,
    s.`destination_facility_source`,
    s.`distance_source`,
    s.`distance_miles`,
    s.`volume_cubic_in`,
    s.`material_cost`,
    s.`transportation_cost`,
    s.`actual_shipping_charge`,
    s.`shipping_margin`,
    s.`loss_reason`
FROM `shipping_cost_calculation_stage` s
WHERE s.`batch_id` = (
    SELECT MAX(b.`batch_id`)
    FROM `shipping_cost_backfill_batch` b
)
  AND s.`calculation_status` = 'MERGED'
  AND s.`is_shipping_loss` = 1
ORDER BY s.`shipping_margin` ASC, s.`distance_miles` DESC
LIMIT 20;

SELECT
    HEX(s.`package_id`) AS `package_id_hex`,
    s.`service_type_name`,
    s.`package_flow_type_name`,
    s.`origin_facility_source`,
    s.`destination_facility_source`,
    s.`distance_source`,
    s.`distance_miles`,
    s.`volume_cubic_in`,
    s.`material_cost`,
    s.`transportation_cost`,
    s.`actual_shipping_charge`,
    s.`shipping_margin`
FROM `shipping_cost_calculation_stage` s
WHERE s.`batch_id` = (
    SELECT MAX(b.`batch_id`)
    FROM `shipping_cost_backfill_batch` b
)
  AND s.`calculation_status` = 'MERGED'
  AND s.`is_shipping_loss` = 0
ORDER BY s.`shipping_margin` DESC, s.`distance_miles` DESC
LIMIT 20;

SELECT
    COUNT(*) AS `packages_still_missing_shipping_cost`
FROM `package` p
LEFT JOIN `shipping_cost` sc
    ON sc.`package_id` = p.`package_id`
WHERE sc.`package_id` IS NULL;

SELECT
    COUNT(*) AS `negative_shipping_cost_rows`
FROM `shipping_cost` sc
WHERE sc.`actual_shipping_charge` < 0
   OR sc.`material_cost` < 0
   OR sc.`transportation_cost` < 0;

SELECT
    COUNT(*) AS `loss_margin_sign_mismatches`
FROM `shipping_cost_calculation_stage` s
WHERE s.`batch_id` = (
    SELECT MAX(b.`batch_id`)
    FROM `shipping_cost_backfill_batch` b
)
  AND s.`calculation_status` = 'MERGED'
  AND (
      (s.`is_shipping_loss` = 1 AND s.`shipping_margin` >= 0)
      OR (s.`is_shipping_loss` = 0 AND s.`shipping_margin` < 0)
  );

SELECT
    HEX(b.`max_staged_package_id`) AS `max_staged_package_id_hex`,
    HEX(b.`next_after_package_id`) AS `next_after_package_id_hex`
FROM `shipping_cost_backfill_batch` b
ORDER BY b.`batch_id` DESC
LIMIT 1;
