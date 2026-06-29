USE `postal_bi_system`;

/*
Targeted repair script for packages missing shipping_cost rows.

This script:
  - creates persistent repair staging and unresolved tables keyed by run_id
  - stages only packages missing shipping_cost rows by default
  - reuses the live shipping-cost workflow math and distance precedence
  - inserts only valid shipping_cost rows unless replacement is explicitly allowed
  - logs unresolved packages with concrete reason codes
*/

CREATE TABLE IF NOT EXISTS `pkg_cost_repair_stage_candidate` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `package_status_id` INT DEFAULT NULL,
    `service_type_id` INT DEFAULT NULL,
    `service_type_name` VARCHAR(30) DEFAULT NULL,
    `package_flow_type_id` INT DEFAULT NULL,
    `package_flow_type_name` VARCHAR(30) DEFAULT NULL,
    `weight_oz` DECIMAL(8,2) DEFAULT NULL,
    `length_in` DECIMAL(8,2) DEFAULT NULL,
    `width_in` DECIMAL(8,2) DEFAULT NULL,
    `height_in` DECIMAL(8,2) DEFAULT NULL,
    `sender_customer_id` BINARY(16) DEFAULT NULL,
    `sender_business_id` BINARY(16) DEFAULT NULL,
    `recipient_customer_id` BINARY(16) DEFAULT NULL,
    `sender_territory_id` INT DEFAULT NULL,
    `recipient_territory_id` INT DEFAULT NULL,
    `sender_business_territory_id` INT DEFAULT NULL,
    `estimated_delivery_distance` DECIMAL(10,2) DEFAULT NULL,
    `planned_origin_facility_id` INT DEFAULT NULL,
    `planned_destination_facility_id` INT DEFAULT NULL,
    `sender_customer_preferred_facility_id` INT DEFAULT NULL,
    `sender_business_preferred_facility_id` INT DEFAULT NULL,
    `recipient_preferred_facility_id` INT DEFAULT NULL,
    `has_shippingdetails` TINYINT(1) NOT NULL DEFAULT 0,
    `has_package_route_plan` TINYINT(1) NOT NULL DEFAULT 0,
    `validation_status` VARCHAR(20) NOT NULL DEFAULT 'PENDING',
    `reason_code` VARCHAR(64) DEFAULT NULL,
    `reason_detail` VARCHAR(255) DEFAULT NULL,
    `created_at` TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`),
    KEY `idx_pkg_cost_repair_candidate_run` (`run_id`),
    KEY `idx_pkg_cost_repair_candidate_package` (`package_id`),
    KEY `idx_pkg_cost_repair_candidate_status` (`run_id`, `validation_status`),
    KEY `idx_pkg_cost_repair_candidate_reason` (`run_id`, `reason_code`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `pkg_cost_repair_stage_calculated` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `origin_facility_id` INT DEFAULT NULL,
    `destination_facility_id` INT DEFAULT NULL,
    `distance_miles` DECIMAL(10,2) DEFAULT NULL,
    `material_cost` DECIMAL(12,2) DEFAULT NULL,
    `transportation_cost` DECIMAL(12,2) DEFAULT NULL,
    `actual_shipping_charge` DECIMAL(8,2) DEFAULT NULL,
    `internal_cost` DECIMAL(12,2) DEFAULT NULL,
    `shipping_margin` DECIMAL(12,2) DEFAULT NULL,
    `distance_source` VARCHAR(40) DEFAULT NULL,
    `calculation_status` VARCHAR(20) NOT NULL DEFAULT 'CALCULATED',
    `reason_code` VARCHAR(64) DEFAULT NULL,
    `reason_detail` VARCHAR(255) DEFAULT NULL,
    `created_at` TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`),
    KEY `idx_pkg_cost_repair_calc_run` (`run_id`),
    KEY `idx_pkg_cost_repair_calc_package` (`package_id`),
    KEY `idx_pkg_cost_repair_calc_status` (`run_id`, `calculation_status`),
    KEY `idx_pkg_cost_repair_calc_reason` (`run_id`, `reason_code`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `pkg_cost_repair_unresolved` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) DEFAULT NULL,
    `stage_name` VARCHAR(40) NOT NULL,
    `reason_code` VARCHAR(64) NOT NULL,
    `reason_detail` VARCHAR(255) DEFAULT NULL,
    `created_at` TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
    KEY `idx_pkg_cost_repair_unresolved_run` (`run_id`),
    KEY `idx_pkg_cost_repair_unresolved_run_package` (`run_id`, `package_id`),
    KEY `idx_pkg_cost_repair_unresolved_package` (`package_id`),
    KEY `idx_pkg_cost_repair_unresolved_reason` (`run_id`, `reason_code`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

DELIMITER $$

DROP PROCEDURE IF EXISTS `pkg_cost_RepairMissingShippingCosts` $$

CREATE PROCEDURE `pkg_cost_RepairMissingShippingCosts`(
    IN p_batch_size INT,
    IN p_replace_existing TINYINT
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_run_id CHAR(36) DEFAULT UUID();
    DECLARE v_effective_batch_size INT DEFAULT 100;
    DECLARE v_missing_before INT DEFAULT 0;
    DECLARE v_missing_after INT DEFAULT 0;
    DECLARE v_candidates_staged INT DEFAULT 0;
    DECLARE v_valid_candidates INT DEFAULT 0;
    DECLARE v_unresolved_candidates INT DEFAULT 0;
    DECLARE v_shipping_cost_rows_inserted INT DEFAULT 0;
    DECLARE v_shipping_cost_rows_replaced INT DEFAULT 0;
    DECLARE v_existing_at_merge INT DEFAULT 0;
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

        INSERT INTO `pkg_cost_repair_unresolved` (
            `run_id`,
            `package_id`,
            `stage_name`,
            `reason_code`,
            `reason_detail`
        )
        VALUES (
            v_run_id,
            NULL,
            'PROCEDURE',
            'procedure_error',
            LEFT(
                CONCAT(
                    'Repair procedure failed [',
                    COALESCE(v_mysql_errno, 0),
                    '/',
                    COALESCE(v_sqlstate, '00000'),
                    ']: ',
                    COALESCE(v_message_text, 'Unknown SQL exception.')
                ),
                255
            )
        );

        RESIGNAL;
    END;

    IF p_batch_size IS NOT NULL AND p_batch_size > 0 THEN
        SET v_effective_batch_size = p_batch_size;
    END IF;

    IF p_replace_existing IS NULL THEN
        SET p_replace_existing = 0;
    END IF;

    DELETE FROM `pkg_cost_repair_stage_candidate`
    WHERE `created_at` < (CURRENT_TIMESTAMP - INTERVAL 7 DAY);

    DELETE FROM `pkg_cost_repair_stage_calculated`
    WHERE `created_at` < (CURRENT_TIMESTAMP - INTERVAL 7 DAY);

    DELETE FROM `pkg_cost_repair_unresolved`
    WHERE `created_at` < (CURRENT_TIMESTAMP - INTERVAL 7 DAY);

    SELECT COUNT(*)
    INTO v_missing_before
    FROM `package` p
    LEFT JOIN `shipping_cost` sc
        ON sc.`package_id` = p.`package_id`
    WHERE sc.`package_id` IS NULL;

    START TRANSACTION;

    INSERT INTO `pkg_cost_repair_stage_candidate` (
        `run_id`,
        `package_id`,
        `package_status_id`,
        `service_type_id`,
        `service_type_name`,
        `package_flow_type_id`,
        `package_flow_type_name`,
        `weight_oz`,
        `length_in`,
        `width_in`,
        `height_in`,
        `sender_customer_id`,
        `sender_business_id`,
        `recipient_customer_id`,
        `sender_territory_id`,
        `recipient_territory_id`,
        `sender_business_territory_id`,
        `estimated_delivery_distance`,
        `planned_origin_facility_id`,
        `planned_destination_facility_id`,
        `sender_customer_preferred_facility_id`,
        `sender_business_preferred_facility_id`,
        `recipient_preferred_facility_id`,
        `has_shippingdetails`,
        `has_package_route_plan`,
        `validation_status`
    )
    SELECT
        v_run_id,
        p.`package_id`,
        p.`package_status_id`,
        p.`service_type_id`,
        st.`service_type_name`,
        p.`package_flow_type_id`,
        pft.`package_flow_type_name`,
        p.`weight_oz`,
        p.`length_in`,
        p.`width_in`,
        p.`height_in`,
        p.`sender_customer_id`,
        p.`sender_business_id`,
        p.`recipient_customer_id`,
        sd.`sender_territory_id`,
        sd.`recipient_territory_id`,
        sbiz.`territory_id`,
        sd.`estimated_delivery_distance`,
        prp.`planned_origin_facility_id`,
        prp.`planned_destination_facility_id`,
        scust.`preferred_facility_id`,
        sbiz.`preferred_facility_id`,
        rcust.`preferred_facility_id`,
        CASE WHEN sd.`package_id` IS NULL THEN 0 ELSE 1 END,
        CASE WHEN prp.`package_id` IS NULL THEN 0 ELSE 1 END,
        'PENDING'
    FROM `package` p
    LEFT JOIN `shipping_cost` sc
        ON sc.`package_id` = p.`package_id`
    LEFT JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    LEFT JOIN `package_flow_type` pft
        ON pft.`package_flow_type_id` = p.`package_flow_type_id`
    LEFT JOIN `shippingdetails` sd
        ON sd.`package_id` = p.`package_id`
    LEFT JOIN `package_route_plan` prp
        ON prp.`package_id` = p.`package_id`
    LEFT JOIN `customer` scust
        ON scust.`customer_id` = p.`sender_customer_id`
    LEFT JOIN `business` sbiz
        ON sbiz.`business_id` = p.`sender_business_id`
    LEFT JOIN `customer` rcust
        ON rcust.`customer_id` = p.`recipient_customer_id`
    WHERE sc.`package_id` IS NULL
    ORDER BY p.`package_id`
    LIMIT v_effective_batch_size;

    SELECT COUNT(*)
    INTO v_candidates_staged
    FROM `pkg_cost_repair_stage_candidate`
    WHERE `run_id` = v_run_id;

    UPDATE `pkg_cost_repair_stage_candidate` c
    LEFT JOIN `shipping_cost` sc
        ON sc.`package_id` = c.`package_id`
    LEFT JOIN `service_type` st
        ON st.`service_type_id` = c.`service_type_id`
    LEFT JOIN `package_flow_type` pft
        ON pft.`package_flow_type_id` = c.`package_flow_type_id`
    LEFT JOIN `package_status` ps
        ON ps.`package_status_id` = c.`package_status_id`
    SET c.`validation_status` = CASE
            WHEN c.`package_id` IS NULL THEN 'INVALID'
            WHEN p_replace_existing = 0 AND sc.`package_id` IS NOT NULL THEN 'INVALID'
            WHEN c.`package_flow_type_id` IS NULL THEN 'INVALID'
            WHEN c.`service_type_id` IS NULL THEN 'INVALID'
            WHEN c.`package_status_id` IS NULL THEN 'INVALID'
            WHEN c.`weight_oz` IS NULL
              OR c.`length_in` IS NULL
              OR c.`width_in` IS NULL
              OR c.`height_in` IS NULL THEN 'INVALID'
            WHEN c.`weight_oz` <= 0
              OR c.`length_in` <= 0
              OR c.`width_in` <= 0
              OR c.`height_in` <= 0 THEN 'INVALID'
            WHEN st.`service_type_id` IS NULL THEN 'INVALID'
            WHEN pft.`package_flow_type_id` IS NULL THEN 'INVALID'
            WHEN ps.`package_status_id` IS NULL THEN 'INVALID'
            ELSE 'VALID'
        END,
        c.`reason_code` = CASE
            WHEN c.`package_id` IS NULL THEN 'missing_required_package_attribute'
            WHEN p_replace_existing = 0 AND sc.`package_id` IS NOT NULL THEN 'duplicate_shipping_cost_exists'
            WHEN c.`package_flow_type_id` IS NULL
              OR c.`service_type_id` IS NULL
              OR c.`package_status_id` IS NULL
              OR c.`weight_oz` IS NULL
              OR c.`length_in` IS NULL
              OR c.`width_in` IS NULL
              OR c.`height_in` IS NULL THEN 'missing_required_package_attribute'
            WHEN c.`weight_oz` <= 0
              OR c.`length_in` <= 0
              OR c.`width_in` <= 0
              OR c.`height_in` <= 0 THEN 'invalid_package_dimensions'
            WHEN st.`service_type_id` IS NULL THEN 'missing_service_type_lookup'
            WHEN pft.`package_flow_type_id` IS NULL THEN 'missing_flow_type_lookup'
            WHEN ps.`package_status_id` IS NULL THEN 'missing_package_status_lookup'
            ELSE NULL
        END,
        c.`reason_detail` = CASE
            WHEN c.`package_id` IS NULL THEN 'Candidate row is missing package_id.'
            WHEN p_replace_existing = 0 AND sc.`package_id` IS NOT NULL THEN 'shipping_cost row already exists at validation time.'
            WHEN c.`package_flow_type_id` IS NULL THEN 'package.package_flow_type_id is required.'
            WHEN c.`service_type_id` IS NULL THEN 'package.service_type_id is required.'
            WHEN c.`package_status_id` IS NULL THEN 'package.package_status_id is required.'
            WHEN c.`weight_oz` IS NULL THEN 'package.weight_oz is required.'
            WHEN c.`length_in` IS NULL THEN 'package.length_in is required.'
            WHEN c.`width_in` IS NULL THEN 'package.width_in is required.'
            WHEN c.`height_in` IS NULL THEN 'package.height_in is required.'
            WHEN c.`weight_oz` <= 0
              OR c.`length_in` <= 0
              OR c.`width_in` <= 0
              OR c.`height_in` <= 0 THEN 'Package dimensions and weight must be positive.'
            WHEN st.`service_type_id` IS NULL THEN 'service_type lookup row is missing.'
            WHEN pft.`package_flow_type_id` IS NULL THEN 'package_flow_type lookup row is missing.'
            WHEN ps.`package_status_id` IS NULL THEN 'package_status lookup row is missing.'
            ELSE NULL
        END
    WHERE c.`run_id` = v_run_id;

    UPDATE `pkg_cost_repair_stage_candidate`
    SET `validation_status` = 'VALID'
    WHERE `run_id` = v_run_id
      AND `validation_status` = 'PENDING';

    INSERT INTO `pkg_cost_repair_unresolved` (
        `run_id`,
        `package_id`,
        `stage_name`,
        `reason_code`,
        `reason_detail`
    )
    SELECT
        c.`run_id`,
        c.`package_id`,
        'CANDIDATE',
        c.`reason_code`,
        c.`reason_detail`
    FROM `pkg_cost_repair_stage_candidate` c
    WHERE c.`run_id` = v_run_id
      AND c.`validation_status` = 'INVALID';

    INSERT INTO `pkg_cost_repair_stage_calculated` (
        `run_id`,
        `package_id`,
        `origin_facility_id`,
        `destination_facility_id`,
        `distance_miles`,
        `material_cost`,
        `transportation_cost`,
        `actual_shipping_charge`,
        `internal_cost`,
        `shipping_margin`,
        `distance_source`,
        `calculation_status`,
        `reason_code`,
        `reason_detail`
    )
    WITH
    `mail_proc_type` AS (
        SELECT ft.`facility_type_id`
        FROM `facility_type` ft
        WHERE ft.`is_active` = 1
          AND (
              ft.`facility_type_code` = 'MAIL_PROC'
              OR ft.`facility_type_name` = 'Mail Processing'
          )
        ORDER BY (ft.`facility_type_code` = 'MAIL_PROC') DESC, ft.`facility_type_id`
        LIMIT 1
    ),
    `post_type` AS (
        SELECT ft.`facility_type_id`
        FROM `facility_type` ft
        WHERE ft.`is_active` = 1
          AND (
              ft.`facility_type_code` = 'POST'
              OR ft.`facility_type_name` = 'Post Office'
          )
        ORDER BY (ft.`facility_type_code` = 'POST') DESC, ft.`facility_type_id`
        LIMIT 1
    ),
    `valid_candidates` AS (
        SELECT c.*
        FROM `pkg_cost_repair_stage_candidate` c
        WHERE c.`run_id` = v_run_id
          AND c.`validation_status` = 'VALID'
    ),
    `sender_business_pref` AS (
        SELECT vc.`package_id`, f.`facility_id`
        FROM `valid_candidates` vc
        JOIN `facility` f
            ON f.`facility_id` = vc.`sender_business_preferred_facility_id`
        JOIN `mail_proc_type` mpt
            ON f.`facility_type_id` = mpt.`facility_type_id`
        WHERE vc.`package_flow_type_name` = 'B2C'
    ),
    `sender_customer_pref` AS (
        SELECT vc.`package_id`, f.`facility_id`
        FROM `valid_candidates` vc
        JOIN `facility` f
            ON f.`facility_id` = vc.`sender_customer_preferred_facility_id`
        JOIN `post_type` pt
            ON f.`facility_type_id` = pt.`facility_type_id`
        WHERE vc.`package_flow_type_name` = 'P2P'
    ),
    `recipient_pref` AS (
        SELECT vc.`package_id`, f.`facility_id`
        FROM `valid_candidates` vc
        JOIN `facility` f
            ON f.`facility_id` = vc.`recipient_preferred_facility_id`
    ),
    `origin_nearest` AS (
        SELECT
            vc.`package_id`,
            f.`facility_id`,
            ROW_NUMBER() OVER (
                PARTITION BY vc.`package_id`
                ORDER BY
                    CASE
                        WHEN f.`territory_id` = CASE
                            WHEN vc.`package_flow_type_name` = 'B2C' THEN COALESCE(vc.`sender_territory_id`, vc.`sender_business_territory_id`)
                            ELSE vc.`sender_territory_id`
                        END THEN 0
                        ELSE 1
                    END,
                    CASE
                        WHEN src_zg.`latitude` IS NOT NULL
                         AND src_zg.`longitude` IS NOT NULL
                         AND fac_zg.`latitude` IS NOT NULL
                         AND fac_zg.`longitude` IS NOT NULL THEN 0
                        ELSE 1
                    END,
                    CASE
                        WHEN src_zg.`latitude` IS NOT NULL
                         AND src_zg.`longitude` IS NOT NULL
                         AND fac_zg.`latitude` IS NOT NULL
                         AND fac_zg.`longitude` IS NOT NULL
                        THEN ST_Distance_Sphere(
                            POINT(fac_zg.`longitude`, fac_zg.`latitude`),
                            POINT(src_zg.`longitude`, src_zg.`latitude`)
                        )
                        ELSE 999999999
                    END,
                    f.`facility_id`
            ) AS `rn`
        FROM `valid_candidates` vc
        JOIN `facility` f
            ON 1 = 1
        LEFT JOIN `territory` fac_t
            ON fac_t.`territory_id` = f.`territory_id`
        LEFT JOIN `zip_geo` fac_zg
            ON fac_zg.`zip_code` = LEFT(TRIM(fac_t.`zip_code`), 5)
        LEFT JOIN `territory` src_t
            ON src_t.`territory_id` = CASE
                WHEN vc.`package_flow_type_name` = 'B2C' THEN COALESCE(vc.`sender_territory_id`, vc.`sender_business_territory_id`)
                ELSE vc.`sender_territory_id`
            END
        LEFT JOIN `zip_geo` src_zg
            ON src_zg.`zip_code` = LEFT(TRIM(src_t.`zip_code`), 5)
        WHERE (
                vc.`package_flow_type_name` = 'B2C'
                AND f.`facility_type_id` = (SELECT `facility_type_id` FROM `mail_proc_type`)
              )
           OR (
                vc.`package_flow_type_name` = 'P2P'
                AND f.`facility_type_id` = (SELECT `facility_type_id` FROM `post_type`)
              )
    ),
    `destination_nearest` AS (
        SELECT
            vc.`package_id`,
            f.`facility_id`,
            ROW_NUMBER() OVER (
                PARTITION BY vc.`package_id`
                ORDER BY
                    CASE
                        WHEN f.`territory_id` = vc.`recipient_territory_id` THEN 0
                        ELSE 1
                    END,
                    CASE
                        WHEN dst_zg.`latitude` IS NOT NULL
                         AND dst_zg.`longitude` IS NOT NULL
                         AND fac_zg.`latitude` IS NOT NULL
                         AND fac_zg.`longitude` IS NOT NULL THEN 0
                        ELSE 1
                    END,
                    CASE
                        WHEN dst_zg.`latitude` IS NOT NULL
                         AND dst_zg.`longitude` IS NOT NULL
                         AND fac_zg.`latitude` IS NOT NULL
                         AND fac_zg.`longitude` IS NOT NULL
                        THEN ST_Distance_Sphere(
                            POINT(fac_zg.`longitude`, fac_zg.`latitude`),
                            POINT(dst_zg.`longitude`, dst_zg.`latitude`)
                        )
                        ELSE 999999999
                    END,
                    f.`facility_id`
            ) AS `rn`
        FROM `valid_candidates` vc
        JOIN `facility` f
            ON f.`facility_type_id` = (SELECT `facility_type_id` FROM `post_type`)
        LEFT JOIN `territory` fac_t
            ON fac_t.`territory_id` = f.`territory_id`
        LEFT JOIN `zip_geo` fac_zg
            ON fac_zg.`zip_code` = LEFT(TRIM(fac_t.`zip_code`), 5)
        LEFT JOIN `territory` dst_t
            ON dst_t.`territory_id` = vc.`recipient_territory_id`
        LEFT JOIN `zip_geo` dst_zg
            ON dst_zg.`zip_code` = LEFT(TRIM(dst_t.`zip_code`), 5)
    ),
    `resolved_facilities` AS (
        SELECT
            vc.`package_id`,
            CASE
                WHEN vc.`planned_origin_facility_id` IS NOT NULL
                 AND vc.`planned_destination_facility_id` IS NOT NULL THEN vc.`planned_origin_facility_id`
                WHEN vc.`package_flow_type_name` = 'B2C' THEN COALESCE(sbp.`facility_id`, onf.`facility_id`)
                WHEN vc.`package_flow_type_name` = 'P2P' THEN COALESCE(scp.`facility_id`, onf.`facility_id`)
                ELSE onf.`facility_id`
            END AS `origin_facility_id`,
            CASE
                WHEN vc.`planned_origin_facility_id` IS NOT NULL
                 AND vc.`planned_destination_facility_id` IS NOT NULL THEN vc.`planned_destination_facility_id`
                WHEN rp.`facility_id` IS NOT NULL THEN rp.`facility_id`
                ELSE dnf.`facility_id`
            END AS `destination_facility_id`,
            CASE
                WHEN vc.`estimated_delivery_distance` IS NOT NULL
                 AND vc.`estimated_delivery_distance` > 0 THEN 'SHIPPINGDETAILS_ESTIMATED_DISTANCE'
                ELSE 'FACILITY_GEOGRAPHY'
            END AS `distance_source`
        FROM `valid_candidates` vc
        LEFT JOIN `sender_business_pref` sbp
            ON sbp.`package_id` = vc.`package_id`
        LEFT JOIN `sender_customer_pref` scp
            ON scp.`package_id` = vc.`package_id`
        LEFT JOIN `recipient_pref` rp
            ON rp.`package_id` = vc.`package_id`
        LEFT JOIN `origin_nearest` onf
            ON onf.`package_id` = vc.`package_id`
           AND onf.`rn` = 1
        LEFT JOIN `destination_nearest` dnf
            ON dnf.`package_id` = vc.`package_id`
           AND dnf.`rn` = 1
    ),
    `resolved_distance` AS (
        SELECT
            vc.`package_id`,
            rf.`origin_facility_id`,
            rf.`destination_facility_id`,
            rf.`distance_source`,
            CASE
                WHEN vc.`estimated_delivery_distance` IS NOT NULL
                 AND vc.`estimated_delivery_distance` > 0 THEN ROUND(vc.`estimated_delivery_distance`, 2)
                WHEN origin_zg.`latitude` IS NOT NULL
                 AND origin_zg.`longitude` IS NOT NULL
                 AND destination_zg.`latitude` IS NOT NULL
                 AND destination_zg.`longitude` IS NOT NULL THEN ROUND(
                    ST_Distance_Sphere(
                        POINT(origin_zg.`longitude`, origin_zg.`latitude`),
                        POINT(destination_zg.`longitude`, destination_zg.`latitude`)
                    ) / 1609.344,
                    2
                )
                ELSE NULL
            END AS `distance_miles`
        FROM `valid_candidates` vc
        LEFT JOIN `resolved_facilities` rf
            ON rf.`package_id` = vc.`package_id`
        LEFT JOIN `facility` origin_f
            ON origin_f.`facility_id` = rf.`origin_facility_id`
        LEFT JOIN `territory` origin_t
            ON origin_t.`territory_id` = origin_f.`territory_id`
        LEFT JOIN `zip_geo` origin_zg
            ON origin_zg.`zip_code` = LEFT(TRIM(origin_t.`zip_code`), 5)
        LEFT JOIN `facility` destination_f
            ON destination_f.`facility_id` = rf.`destination_facility_id`
        LEFT JOIN `territory` destination_t
            ON destination_t.`territory_id` = destination_f.`territory_id`
        LEFT JOIN `zip_geo` destination_zg
            ON destination_zg.`zip_code` = LEFT(TRIM(destination_t.`zip_code`), 5)
    ),
    `costed` AS (
        SELECT
            vc.`package_id`,
            rd.`origin_facility_id`,
            rd.`destination_facility_id`,
            rd.`distance_source`,
            rd.`distance_miles`,
            ROUND(
                0.75
                + ((vc.`length_in` * vc.`width_in` * vc.`height_in`) * 0.0008)
                + (vc.`weight_oz` * 0.015)
                + CASE
                    WHEN LEAST(vc.`length_in`, vc.`width_in`, vc.`height_in`) > 0
                     AND (
                         GREATEST(vc.`length_in`, vc.`width_in`, vc.`height_in`)
                         / LEAST(vc.`length_in`, vc.`width_in`, vc.`height_in`)
                     ) >= 4.0 THEN 1.25
                    ELSE 0.00
                  END,
                2
            ) AS `material_cost`,
            ROUND(
                1.50
                + (rd.`distance_miles` * 0.035)
                + ((vc.`weight_oz` / 16.0) * 0.12)
                + CASE
                    WHEN vc.`service_type_name` = 'Delivery' THEN 1.50
                    WHEN vc.`service_type_name` = 'Pickup' THEN 0.40
                    WHEN vc.`service_type_name` = 'SmartLocker' THEN 0.75
                    ELSE 0.75
                  END,
                2
            ) AS `transportation_cost`
        FROM `valid_candidates` vc
        LEFT JOIN `resolved_distance` rd
            ON rd.`package_id` = vc.`package_id`
    )
    SELECT
        v_run_id,
        vc.`package_id`,
        rd.`origin_facility_id`,
        rd.`destination_facility_id`,
        rd.`distance_miles`,
        costed.`material_cost`,
        costed.`transportation_cost`,
        CASE
            WHEN costed.`material_cost` IS NOT NULL
             AND costed.`transportation_cost` IS NOT NULL THEN ROUND(
                GREATEST(
                    (costed.`material_cost` + costed.`transportation_cost`) + 1.00,
                    (costed.`material_cost` + costed.`transportation_cost`) * 1.25
                ),
                2
            )
            ELSE NULL
        END AS `actual_shipping_charge`,
        CASE
            WHEN costed.`material_cost` IS NOT NULL
             AND costed.`transportation_cost` IS NOT NULL THEN ROUND(
                costed.`material_cost` + costed.`transportation_cost`,
                2
            )
            ELSE NULL
        END AS `internal_cost`,
        CASE
            WHEN costed.`material_cost` IS NOT NULL
             AND costed.`transportation_cost` IS NOT NULL THEN ROUND(
                ROUND(
                    GREATEST(
                        (costed.`material_cost` + costed.`transportation_cost`) + 1.00,
                        (costed.`material_cost` + costed.`transportation_cost`) * 1.25
                    ),
                    2
                ) - (costed.`material_cost` + costed.`transportation_cost`),
                2
            )
            ELSE NULL
        END AS `shipping_margin`,
        rd.`distance_source`,
        CASE
            WHEN rd.`distance_miles` IS NULL OR rd.`distance_miles` <= 0 THEN 'INVALID'
            WHEN costed.`material_cost` IS NULL
              OR costed.`transportation_cost` IS NULL THEN 'INVALID'
            ELSE 'READY'
        END AS `calculation_status`,
        CASE
            WHEN rd.`distance_miles` IS NULL OR rd.`distance_miles` <= 0 THEN
                CASE
                    WHEN vc.`has_shippingdetails` = 0
                     AND vc.`has_package_route_plan` = 0
                     AND vc.`estimated_delivery_distance` IS NULL THEN 'missing_shippingdetails'
                    ELSE 'missing_transportation_source'
                END
            WHEN costed.`material_cost` IS NULL
              OR costed.`transportation_cost` IS NULL THEN 'calculated_cost_null'
            ELSE NULL
        END AS `reason_code`,
        CASE
            WHEN rd.`distance_miles` IS NULL OR rd.`distance_miles` <= 0 THEN
                CASE
                    WHEN vc.`has_shippingdetails` = 0
                     AND vc.`has_package_route_plan` = 0
                     AND vc.`estimated_delivery_distance` IS NULL
                    THEN 'No shippingdetails row or alternate route/distance source was available.'
                    ELSE 'Unable to resolve transportation distance from estimated distance, route plan, or facility geography.'
                END
            WHEN costed.`material_cost` IS NULL THEN 'Material cost calculation returned NULL.'
            WHEN costed.`transportation_cost` IS NULL THEN 'Transportation cost calculation returned NULL.'
            ELSE NULL
        END AS `reason_detail`
    FROM `valid_candidates` vc
    LEFT JOIN `resolved_distance` rd
        ON rd.`package_id` = vc.`package_id`
    LEFT JOIN `costed`
        ON costed.`package_id` = vc.`package_id`;

    INSERT INTO `pkg_cost_repair_unresolved` (
        `run_id`,
        `package_id`,
        `stage_name`,
        `reason_code`,
        `reason_detail`
    )
    SELECT
        c.`run_id`,
        c.`package_id`,
        'CALCULATED',
        c.`reason_code`,
        c.`reason_detail`
    FROM `pkg_cost_repair_stage_calculated` c
    WHERE c.`run_id` = v_run_id
      AND c.`calculation_status` <> 'READY';

    SELECT COUNT(*)
    INTO v_valid_candidates
    FROM `pkg_cost_repair_stage_calculated`
    WHERE `run_id` = v_run_id
      AND `calculation_status` = 'READY';

    IF p_replace_existing = 1 THEN
        SELECT COUNT(*)
        INTO v_existing_at_merge
        FROM `pkg_cost_repair_stage_calculated` c
        JOIN `shipping_cost` sc
            ON sc.`package_id` = c.`package_id`
        WHERE c.`run_id` = v_run_id
          AND c.`calculation_status` = 'READY';

        INSERT INTO `shipping_cost` (
            `package_id`,
            `actual_shipping_charge`,
            `material_cost`,
            `transportation_cost`,
            `charge_source`,
            `charge_recorded_at`
        )
        SELECT
            c.`package_id`,
            c.`actual_shipping_charge`,
            c.`material_cost`,
            c.`transportation_cost`,
            'pkg_cost_RepairMissingShippingCosts',
            CURRENT_TIMESTAMP
        FROM `pkg_cost_repair_stage_calculated` c
        WHERE c.`run_id` = v_run_id
          AND c.`calculation_status` = 'READY'
        ON DUPLICATE KEY UPDATE
            `actual_shipping_charge` = VALUES(`actual_shipping_charge`),
            `material_cost` = VALUES(`material_cost`),
            `transportation_cost` = VALUES(`transportation_cost`),
            `charge_source` = VALUES(`charge_source`),
            `charge_recorded_at` = VALUES(`charge_recorded_at`);

        SET v_shipping_cost_rows_replaced = v_existing_at_merge;
        SET v_shipping_cost_rows_inserted = GREATEST(v_valid_candidates - v_existing_at_merge, 0);
    ELSE
        INSERT INTO `pkg_cost_repair_unresolved` (
            `run_id`,
            `package_id`,
            `stage_name`,
            `reason_code`,
            `reason_detail`
        )
        SELECT
            v_run_id,
            c.`package_id`,
            'MERGE',
            'duplicate_shipping_cost_exists',
            'shipping_cost row existed by merge time and replacement mode was disabled.'
        FROM `pkg_cost_repair_stage_calculated` c
        JOIN `shipping_cost` sc
            ON sc.`package_id` = c.`package_id`
        WHERE c.`run_id` = v_run_id
          AND c.`calculation_status` = 'READY';

        INSERT INTO `shipping_cost` (
            `package_id`,
            `actual_shipping_charge`,
            `material_cost`,
            `transportation_cost`,
            `charge_source`,
            `charge_recorded_at`
        )
        SELECT
            c.`package_id`,
            c.`actual_shipping_charge`,
            c.`material_cost`,
            c.`transportation_cost`,
            'pkg_cost_RepairMissingShippingCosts',
            CURRENT_TIMESTAMP
        FROM `pkg_cost_repair_stage_calculated` c
        LEFT JOIN `shipping_cost` sc
            ON sc.`package_id` = c.`package_id`
        WHERE c.`run_id` = v_run_id
          AND c.`calculation_status` = 'READY'
          AND sc.`package_id` IS NULL;

        SET v_shipping_cost_rows_inserted = ROW_COUNT();
        SET v_shipping_cost_rows_replaced = 0;
    END IF;

    SELECT COUNT(DISTINCT `package_id`)
    INTO v_unresolved_candidates
    FROM `pkg_cost_repair_unresolved`
    WHERE `run_id` = v_run_id
      AND `package_id` IS NOT NULL;

    SELECT COUNT(*)
    INTO v_missing_after
    FROM `package` p
    LEFT JOIN `shipping_cost` sc
        ON sc.`package_id` = p.`package_id`
    WHERE sc.`package_id` IS NULL;

    COMMIT;

    SELECT
        v_run_id AS `run_id`,
        v_missing_before AS `missing_before`,
        v_candidates_staged AS `candidates_staged`,
        v_valid_candidates AS `valid_candidates`,
        v_unresolved_candidates AS `unresolved_candidates`,
        v_shipping_cost_rows_inserted AS `shipping_cost_rows_inserted`,
        v_shipping_cost_rows_replaced AS `shipping_cost_rows_replaced`,
        v_missing_after AS `missing_after`;

    SELECT
        u.`reason_code`,
        COUNT(*) AS `reason_count`
    FROM `pkg_cost_repair_unresolved` u
    WHERE u.`run_id` = v_run_id
    GROUP BY u.`reason_code`
    ORDER BY `reason_count` DESC, u.`reason_code`;

    SELECT
        HEX(u.`package_id`) AS `package_id_hex`,
        u.`reason_code`,
        u.`reason_detail`
    FROM `pkg_cost_repair_unresolved` u
    WHERE u.`run_id` = v_run_id
      AND u.`package_id` IS NOT NULL
    ORDER BY u.`reason_code`, u.`package_id`;

    SELECT
        (SELECT COUNT(*) FROM `package`) AS `total_packages`,
        (SELECT COUNT(*) FROM `shipping_cost`) AS `total_shipping_cost_records`,
        (SELECT COUNT(DISTINCT `package_id`) FROM `shipping_cost`) AS `distinct_shipping_cost_package_ids`,
        (
            SELECT COUNT(*)
            FROM `package` p
            LEFT JOIN `shipping_cost` sc
                ON sc.`package_id` = p.`package_id`
            WHERE sc.`package_id` IS NULL
        ) AS `packages_missing_shipping_cost`,
        (
            SELECT COUNT(*)
            FROM (
                SELECT sc.`package_id`
                FROM `shipping_cost` sc
                GROUP BY sc.`package_id`
                HAVING COUNT(*) > 1
            ) dup
        ) AS `duplicate_shipping_cost_package_ids`,
        (
            SELECT COUNT(*)
            FROM `shipping_cost` sc
            LEFT JOIN `package` p
                ON p.`package_id` = sc.`package_id`
            WHERE p.`package_id` IS NULL
        ) AS `orphan_shipping_cost_records`;

    SELECT
        COUNT(*) AS `newly_repaired_rows_checked`,
        SUM(CASE WHEN sc.`actual_shipping_charge` IS NULL THEN 1 ELSE 0 END) AS `null_actual_shipping_charge_count`,
        SUM(CASE WHEN sc.`material_cost` IS NULL THEN 1 ELSE 0 END) AS `null_material_cost_count`,
        SUM(CASE WHEN sc.`transportation_cost` IS NULL THEN 1 ELSE 0 END) AS `null_transportation_cost_count`,
        SUM(
            CASE
                WHEN sc.`actual_shipping_charge` IS NULL
                  OR sc.`material_cost` IS NULL
                  OR sc.`transportation_cost` IS NULL THEN 1
                ELSE 0
            END
        ) AS `rows_with_any_required_null`
    FROM `shipping_cost` sc
    JOIN `pkg_cost_repair_stage_calculated` c
        ON c.`package_id` = sc.`package_id`
    WHERE c.`run_id` = v_run_id
      AND c.`calculation_status` = 'READY';

    SELECT
        v_run_id AS `run_id`,
        'pkg_cost_repair_stage_candidate, pkg_cost_repair_stage_calculated, pkg_cost_repair_unresolved' AS `staging_tables`;
END $$

DELIMITER ;

-- CALL `pkg_cost_RepairMissingShippingCosts`(100, 0);

SELECT COUNT(*) AS `packages_missing_shipping_cost`
FROM `package` p
LEFT JOIN `shipping_cost` sc
    ON sc.`package_id` = p.`package_id`
WHERE sc.`package_id` IS NULL;

SELECT HEX(p.`package_id`) AS `package_id_hex`
FROM `package` p
LEFT JOIN `shipping_cost` sc
    ON sc.`package_id` = p.`package_id`
WHERE sc.`package_id` IS NULL
ORDER BY p.`package_id`;

SELECT HEX(sc.`package_id`) AS `package_id_hex`, COUNT(*) AS `record_count`
FROM `shipping_cost` sc
GROUP BY sc.`package_id`
HAVING COUNT(*) > 1;

SELECT
    (SELECT COUNT(*) FROM `package`) AS `total_packages`,
    (SELECT COUNT(*) FROM `shipping_cost`) AS `total_shipping_cost_records`,
    (SELECT COUNT(DISTINCT `package_id`) FROM `shipping_cost`) AS `distinct_shipping_cost_package_ids`,
    (
        SELECT COUNT(*)
        FROM `package` p
        LEFT JOIN `shipping_cost` sc
            ON sc.`package_id` = p.`package_id`
        WHERE sc.`package_id` IS NULL
    ) AS `packages_missing_shipping_cost`;
