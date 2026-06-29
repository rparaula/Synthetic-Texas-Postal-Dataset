USE `postal_bi_system`;

/*
  pkg_backfill_FinalMileServiceMovements.sql

  Purpose:
    - simulate the final 2 service-specific package_movement rows for packages
      whose current latest movement is Sorted At Facility at their planned
      destination facility
    - use run-scoped physical staging tables so MySQL never reopens session-only
      staging objects during set-based processing
    - preserve schema-driven service mapping and staffing-rule employee logic
*/

CREATE TABLE IF NOT EXISTS `pkg_fm_stage_service_event_map` (
    `run_id` CHAR(36) NOT NULL,
    `service_type_id` INT NOT NULL,
    `service_type_name` VARCHAR(30) NOT NULL,
    `row1_event_type_id` INT DEFAULT NULL,
    `row1_event_type_name` VARCHAR(80) DEFAULT NULL,
    `row1_status_id` INT DEFAULT NULL,
    `row1_status_name` VARCHAR(30) DEFAULT NULL,
    `row2_event_type_id` INT DEFAULT NULL,
    `row2_event_type_name` VARCHAR(80) DEFAULT NULL,
    `row2_status_id` INT DEFAULT NULL,
    `row2_status_name` VARCHAR(30) DEFAULT NULL,
    `final_status_id` INT DEFAULT NULL,
    `final_status_name` VARCHAR(30) DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `service_type_id`),
    KEY `idx_pkg_fm_sem_run_service` (`run_id`, `service_type_name`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `pkg_fm_stage_candidates` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `package_flow_type_id` INT NOT NULL,
    `package_flow_type_name` VARCHAR(30) NOT NULL,
    `service_type_id` INT NOT NULL,
    `service_type_name` VARCHAR(30) NOT NULL,
    `planned_destination_facility_id` INT DEFAULT NULL,
    `destination_facility_type_id` INT DEFAULT NULL,
    `destination_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `latest_movement_id` INT NOT NULL,
    `latest_event_type_id` INT NOT NULL,
    `latest_event_type_name` VARCHAR(80) NOT NULL,
    `latest_event_timestamp` DATETIME NOT NULL,
    `latest_facility_id` INT DEFAULT NULL,
    `current_package_status_id` INT NOT NULL,
    `current_package_status_name` VARCHAR(30) NOT NULL,
    `row1_event_type_id` INT DEFAULT NULL,
    `row2_event_type_id` INT DEFAULT NULL,
    `existing_row1_timestamp` DATETIME DEFAULT NULL,
    `existing_row2_timestamp` DATETIME DEFAULT NULL,
    `seed_a` BIGINT UNSIGNED NOT NULL,
    `seed_b` BIGINT UNSIGNED NOT NULL,
    `seed_c` BIGINT UNSIGNED NOT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`),
    KEY `idx_pkg_fm_candidates_run_service` (`run_id`, `service_type_id`),
    KEY `idx_pkg_fm_candidates_run_dest` (`run_id`, `planned_destination_facility_id`),
    KEY `idx_pkg_fm_candidates_run_latest` (`run_id`, `latest_event_timestamp`, `package_id`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `pkg_fm_stage_candidate_facilities` (
    `run_id` CHAR(36) NOT NULL,
    `facility_id` INT NOT NULL,
    `facility_type_id` INT NOT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `facility_id`),
    KEY `idx_pkg_fm_candidate_facilities_run_type` (`run_id`, `facility_type_id`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `pkg_fm_stage_employee_pool` (
    `run_id` CHAR(36) NOT NULL,
    `facility_id` INT NOT NULL,
    `department_type_id` INT NOT NULL,
    `employee_id` INT NOT NULL,
    `employee_rank` INT NOT NULL,
    `employee_count` INT NOT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `facility_id`, `department_type_id`, `employee_rank`),
    UNIQUE KEY `ux_pkg_fm_employee_pool_employee` (`run_id`, `facility_id`, `department_type_id`, `employee_id`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `pkg_fm_stage_employee_counts` (
    `run_id` CHAR(36) NOT NULL,
    `facility_id` INT NOT NULL,
    `department_type_id` INT NOT NULL,
    `employee_count` INT NOT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `facility_id`, `department_type_id`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `pkg_fm_stage_sequence_times` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `latest_event_timestamp` DATETIME NOT NULL,
    `row1_timestamp` DATETIME NOT NULL,
    `row2_timestamp` DATETIME NOT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`),
    KEY `idx_pkg_fm_sequence_times_run_row1` (`run_id`, `row1_timestamp`),
    KEY `idx_pkg_fm_sequence_times_run_row2` (`run_id`, `row2_timestamp`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `pkg_fm_stage_generated` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `movement_sequence` TINYINT NOT NULL,
    `package_flow_type_id` INT NOT NULL,
    `package_flow_type_name` VARCHAR(30) NOT NULL,
    `service_type_id` INT NOT NULL,
    `service_type_name` VARCHAR(30) NOT NULL,
    `destination_facility_type_id` INT DEFAULT NULL,
    `destination_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `latest_movement_id` INT NOT NULL,
    `latest_event_timestamp` DATETIME NOT NULL,
    `planned_destination_facility_id` INT NOT NULL,
    `package_movement_event_type_id` INT DEFAULT NULL,
    `event_type_name` VARCHAR(80) DEFAULT NULL,
    `package_status_id` INT DEFAULT NULL,
    `package_status_name` VARCHAR(30) DEFAULT NULL,
    `facility_id` INT DEFAULT NULL,
    `from_facility_id` INT DEFAULT NULL,
    `to_facility_id` INT DEFAULT NULL,
    `processed_by_employee_id` INT DEFAULT NULL,
    `requires_employee` TINYINT(1) DEFAULT NULL,
    `required_department_type_id` INT DEFAULT NULL,
    `employee_pool_count` INT DEFAULT NULL,
    `planned_event_timestamp` DATETIME DEFAULT NULL,
    `movement_note` VARCHAR(500) DEFAULT NULL,
    `final_package_status_id` INT DEFAULT NULL,
    `final_package_status_name` VARCHAR(30) DEFAULT NULL,
    `validation_error` VARCHAR(100) DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`, `movement_sequence`),
    KEY `idx_pkg_fm_generated_run_validation` (`run_id`, `validation_error`),
    KEY `idx_pkg_fm_generated_run_event` (`run_id`, `package_movement_event_type_id`),
    KEY `idx_pkg_fm_generated_run_sequence` (`run_id`, `movement_sequence`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `pkg_fm_stage_completed_packages` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `final_package_status_id` INT NOT NULL,
    `final_package_status_name` VARCHAR(30) NOT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `pkg_fm_stage_unresolved` (
    `run_id` CHAR(36) NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `service_type_name` VARCHAR(30) NOT NULL,
    `destination_facility_id` INT DEFAULT NULL,
    `destination_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `latest_movement_id` INT DEFAULT NULL,
    `latest_event_timestamp` DATETIME DEFAULT NULL,
    `reason_code` VARCHAR(100) NOT NULL,
    `reason_detail` VARCHAR(255) DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`run_id`, `package_id`, `reason_code`),
    KEY `idx_pkg_fm_unresolved_run_reason` (`run_id`, `reason_code`)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS `pkg_final_mile_backfill_unresolved` (
    `package_id` BINARY(16) NOT NULL,
    `service_type_name` VARCHAR(30) NOT NULL,
    `destination_facility_id` INT DEFAULT NULL,
    `destination_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `latest_movement_id` INT DEFAULT NULL,
    `latest_event_timestamp` DATETIME DEFAULT NULL,
    `reason_code` VARCHAR(100) NOT NULL,
    `reason_detail` VARCHAR(255) DEFAULT NULL,
    `first_seen_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `last_seen_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `resolved_at` DATETIME DEFAULT NULL,
    `attempt_count` INT NOT NULL DEFAULT 1,
    PRIMARY KEY (`package_id`, `reason_code`),
    KEY `idx_pkg_final_mile_unresolved_reason` (`reason_code`, `resolved_at`),
    KEY `idx_pkg_final_mile_unresolved_resolved` (`resolved_at`, `last_seen_at`),
    KEY `idx_pkg_final_mile_unresolved_destination` (`destination_facility_id`)
) ENGINE=InnoDB;

DELIMITER $$

DROP PROCEDURE IF EXISTS `pkg_backfill_FinalMileServiceMovements` $$
CREATE PROCEDURE `pkg_backfill_FinalMileServiceMovements`(
    IN `p_batch_size` INT
)
proc_main: BEGIN
    DECLARE v_run_id CHAR(36);
    DECLARE v_batch_size INT DEFAULT 5000;
    DECLARE v_candidate_count INT DEFAULT 0;
    DECLARE v_unresolved_count INT DEFAULT 0;
    DECLARE v_generated_count INT DEFAULT 0;
    DECLARE v_inserted_row1_count INT DEFAULT 0;
    DECLARE v_inserted_row2_count INT DEFAULT 0;
    DECLARE v_completed_count INT DEFAULT 0;
    DECLARE v_updated_count INT DEFAULT 0;
    DECLARE v_remaining_sorted_at_destination_count INT DEFAULT 0;
    DECLARE v_old_skip_transport_recalc TINYINT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        SET @skip_transportation_recalc_during_simulation := v_old_skip_transport_recalc;
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_run_id := UUID();
    SET v_batch_size := CASE
        WHEN COALESCE(p_batch_size, 0) <= 0 THEN 5000
        ELSE p_batch_size
    END;
    SET v_old_skip_transport_recalc := COALESCE(@skip_transportation_recalc_during_simulation, 0);

    DELETE FROM `pkg_fm_stage_service_event_map` WHERE `run_id` = v_run_id;
    DELETE FROM `pkg_fm_stage_candidates` WHERE `run_id` = v_run_id;
    DELETE FROM `pkg_fm_stage_candidate_facilities` WHERE `run_id` = v_run_id;
    DELETE FROM `pkg_fm_stage_employee_pool` WHERE `run_id` = v_run_id;
    DELETE FROM `pkg_fm_stage_employee_counts` WHERE `run_id` = v_run_id;
    DELETE FROM `pkg_fm_stage_sequence_times` WHERE `run_id` = v_run_id;
    DELETE FROM `pkg_fm_stage_generated` WHERE `run_id` = v_run_id;
    DELETE FROM `pkg_fm_stage_completed_packages` WHERE `run_id` = v_run_id;
    DELETE FROM `pkg_fm_stage_unresolved` WHERE `run_id` = v_run_id;

    /*
      Resolve backlog rows that no longer represent an active blockage before
      selecting fresh candidates.
    */
    UPDATE `pkg_final_mile_backfill_unresolved` u
    JOIN `package` p
        ON p.`package_id` = u.`package_id`
    JOIN `package_status` ps
        ON ps.`package_status_id` = p.`package_status_id`
    LEFT JOIN `package_route_plan` prp
        ON prp.`package_id` = p.`package_id`
    LEFT JOIN `package_movement` lm
        ON lm.`package_movement_id` = (
            SELECT pm2.`package_movement_id`
            FROM `package_movement` pm2
            WHERE pm2.`package_id` = p.`package_id`
            ORDER BY pm2.`event_timestamp` DESC, pm2.`package_movement_id` DESC
            LIMIT 1
        )
    LEFT JOIN `package_movement_event_type` lmet
        ON lmet.`package_movement_event_type_id` = lm.`package_movement_event_type_id`
    SET u.`resolved_at` = CURRENT_TIMESTAMP
    WHERE u.`resolved_at` IS NULL
      AND (
          ps.`is_final_status` = 1
          OR lm.`package_movement_id` IS NULL
          OR lmet.`event_type_name` <> 'Sorted At Facility'
          OR prp.`planned_destination_facility_id` IS NOT NULL
             AND lm.`facility_id` <> prp.`planned_destination_facility_id`
      );

    INSERT INTO `pkg_fm_stage_service_event_map` (
        `run_id`,
        `service_type_id`,
        `service_type_name`,
        `row1_event_type_id`,
        `row1_event_type_name`,
        `row1_status_id`,
        `row1_status_name`,
        `row2_event_type_id`,
        `row2_event_type_name`,
        `row2_status_id`,
        `row2_status_name`,
        `final_status_id`,
        `final_status_name`
    )
    SELECT
        v_run_id,
        st.`service_type_id`,
        st.`service_type_name`,
        met1.`package_movement_event_type_id`,
        met1.`event_type_name`,
        ps1.`package_status_id`,
        ps1.`status_name`,
        met2.`package_movement_event_type_id`,
        met2.`event_type_name`,
        CASE
            WHEN st.`service_type_name` = 'Delivery'
                THEN COALESCE(ps2_delivery_preferred.`package_status_id`, ps2_default.`package_status_id`, ps2_delivery_fallback.`package_status_id`)
            ELSE ps2_default.`package_status_id`
        END,
        CASE
            WHEN st.`service_type_name` = 'Delivery'
                THEN COALESCE(ps2_delivery_preferred.`status_name`, ps2_default.`status_name`, ps2_delivery_fallback.`status_name`)
            ELSE ps2_default.`status_name`
        END,
        CASE
            WHEN st.`service_type_name` = 'Delivery'
                THEN COALESCE(ps2_delivery_preferred.`package_status_id`, ps2_default.`package_status_id`, ps2_delivery_fallback.`package_status_id`)
            ELSE ps2_default.`package_status_id`
        END,
        CASE
            WHEN st.`service_type_name` = 'Delivery'
                THEN COALESCE(ps2_delivery_preferred.`status_name`, ps2_default.`status_name`, ps2_delivery_fallback.`status_name`)
            ELSE ps2_default.`status_name`
        END
    FROM `service_type` st
    LEFT JOIN `package_movement_event_type` met1
        ON met1.`event_type_name` = CASE st.`service_type_name`
            WHEN 'Delivery' THEN 'Out For Delivery'
            WHEN 'Pickup' THEN 'Ready For Pickup'
            WHEN 'SmartLocker' THEN 'Placed In SmartLocker'
            ELSE NULL
        END
    LEFT JOIN `package_status` ps1
        ON ps1.`status_name` = met1.`default_package_status_name`
    LEFT JOIN `package_movement_event_type` met2
        ON met2.`event_type_name` = CASE st.`service_type_name`
            WHEN 'Delivery' THEN 'Delivered'
            WHEN 'Pickup' THEN 'Picked Up By Customer'
            WHEN 'SmartLocker' THEN 'Retrieved From SmartLocker'
            ELSE NULL
        END
    LEFT JOIN `package_status` ps2_default
        ON ps2_default.`status_name` = met2.`default_package_status_name`
    LEFT JOIN `package_status` ps2_delivery_preferred
        ON st.`service_type_name` = 'Delivery'
       AND ps2_delivery_preferred.`status_name` = 'Delivered To Address'
    LEFT JOIN `package_status` ps2_delivery_fallback
        ON st.`service_type_name` = 'Delivery'
       AND ps2_delivery_fallback.`status_name` = 'Delivered'
    WHERE st.`service_type_name` IN ('Delivery', 'Pickup', 'SmartLocker');

    INSERT INTO `pkg_fm_stage_unresolved` (
        `run_id`,
        `package_id`,
        `service_type_name`,
        `destination_facility_id`,
        `destination_facility_type_name`,
        `latest_movement_id`,
        `latest_event_timestamp`,
        `reason_code`,
        `reason_detail`
    )
    SELECT
        v_run_id,
        p.`package_id`,
        st.`service_type_name`,
        NULL,
        NULL,
        lm.`package_movement_id`,
        lm.`event_timestamp`,
        'missing_route_plan_destination',
        'package_route_plan.planned_destination_facility_id is missing for a package whose current latest movement is Sorted At Facility.'
    FROM `package` p
    JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    JOIN `package_status` ps
        ON ps.`package_status_id` = p.`package_status_id`
    JOIN `package_movement` lm
        ON lm.`package_movement_id` = (
            SELECT pm2.`package_movement_id`
            FROM `package_movement` pm2
            WHERE pm2.`package_id` = p.`package_id`
            ORDER BY pm2.`event_timestamp` DESC, pm2.`package_movement_id` DESC
            LIMIT 1
        )
    JOIN `package_movement_event_type` lmet
        ON lmet.`package_movement_event_type_id` = lm.`package_movement_event_type_id`
    LEFT JOIN `package_route_plan` prp
        ON prp.`package_id` = p.`package_id`
    WHERE st.`service_type_name` IN ('Delivery', 'Pickup', 'SmartLocker')
      AND ps.`is_final_status` = 0
      AND lmet.`event_type_name` = 'Sorted At Facility'
      AND prp.`planned_destination_facility_id` IS NULL
      AND NOT EXISTS (
          SELECT 1
          FROM `pkg_final_mile_backfill_unresolved` u
          WHERE u.`package_id` = p.`package_id`
            AND u.`resolved_at` IS NULL
      );

    INSERT INTO `pkg_fm_stage_candidates` (
        `run_id`,
        `package_id`,
        `package_flow_type_id`,
        `package_flow_type_name`,
        `service_type_id`,
        `service_type_name`,
        `planned_destination_facility_id`,
        `destination_facility_type_id`,
        `destination_facility_type_name`,
        `latest_movement_id`,
        `latest_event_type_id`,
        `latest_event_type_name`,
        `latest_event_timestamp`,
        `latest_facility_id`,
        `current_package_status_id`,
        `current_package_status_name`,
        `row1_event_type_id`,
        `row2_event_type_id`,
        `existing_row1_timestamp`,
        `existing_row2_timestamp`,
        `seed_a`,
        `seed_b`,
        `seed_c`
    )
    SELECT
        v_run_id,
        p.`package_id`,
        p.`package_flow_type_id`,
        pft.`package_flow_type_name`,
        p.`service_type_id`,
        st.`service_type_name`,
        prp.`planned_destination_facility_id`,
        f.`facility_type_id`,
        ft.`facility_type_name`,
        lm.`package_movement_id`,
        lm.`package_movement_event_type_id`,
        lmet.`event_type_name`,
        lm.`event_timestamp`,
        lm.`facility_id`,
        p.`package_status_id`,
        cps.`status_name`,
        sem.`row1_event_type_id`,
        sem.`row2_event_type_id`,
        (
            SELECT pm_row1.`event_timestamp`
            FROM `package_movement` pm_row1
            WHERE pm_row1.`package_id` = p.`package_id`
              AND pm_row1.`package_movement_event_type_id` = sem.`row1_event_type_id`
            ORDER BY pm_row1.`event_timestamp` DESC, pm_row1.`package_movement_id` DESC
            LIMIT 1
        ),
        (
            SELECT pm_row2.`event_timestamp`
            FROM `package_movement` pm_row2
            WHERE pm_row2.`package_id` = p.`package_id`
              AND pm_row2.`package_movement_event_type_id` = sem.`row2_event_type_id`
            ORDER BY pm_row2.`event_timestamp` DESC, pm_row2.`package_movement_id` DESC
            LIMIT 1
        ),
        CAST(CONV(SUBSTRING(HEX(p.`package_id`), 1, 12), 16, 10) AS UNSIGNED),
        CAST(CONV(SUBSTRING(HEX(p.`package_id`), 11, 12), 16, 10) AS UNSIGNED),
        CAST(CONV(SUBSTRING(HEX(p.`package_id`), 21, 12), 16, 10) AS UNSIGNED)
    FROM `package` p
    JOIN `package_flow_type` pft
        ON pft.`package_flow_type_id` = p.`package_flow_type_id`
    JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    JOIN `package_status` cps
        ON cps.`package_status_id` = p.`package_status_id`
    JOIN `package_movement` lm
        ON lm.`package_movement_id` = (
            SELECT pm2.`package_movement_id`
            FROM `package_movement` pm2
            WHERE pm2.`package_id` = p.`package_id`
            ORDER BY pm2.`event_timestamp` DESC, pm2.`package_movement_id` DESC
            LIMIT 1
        )
    JOIN `package_movement_event_type` lmet
        ON lmet.`package_movement_event_type_id` = lm.`package_movement_event_type_id`
    JOIN `package_route_plan` prp
        ON prp.`package_id` = p.`package_id`
    LEFT JOIN `facility` f
        ON f.`facility_id` = prp.`planned_destination_facility_id`
    LEFT JOIN `facility_type` ft
        ON ft.`facility_type_id` = f.`facility_type_id`
    JOIN `pkg_fm_stage_service_event_map` sem
        ON sem.`run_id` = v_run_id
       AND sem.`service_type_id` = p.`service_type_id`
    WHERE st.`service_type_name` IN ('Delivery', 'Pickup', 'SmartLocker')
      AND cps.`is_final_status` = 0
      AND lmet.`event_type_name` = 'Sorted At Facility'
      AND lm.`facility_id` = prp.`planned_destination_facility_id`
      AND NOT EXISTS (
          SELECT 1
          FROM `pkg_final_mile_backfill_unresolved` u
          WHERE u.`package_id` = p.`package_id`
            AND u.`resolved_at` IS NULL
      )
      AND NOT EXISTS (
          SELECT 1
          FROM `package_movement` pm_hist
          JOIN `package_movement_event_type` met_hist
              ON met_hist.`package_movement_event_type_id` = pm_hist.`package_movement_event_type_id`
          WHERE pm_hist.`package_id` = p.`package_id`
            AND met_hist.`event_type_name` IN (
                'Delivered',
                'Picked Up By Customer',
                'Retrieved From SmartLocker',
                'Returned',
                'Cancelled'
            )
      )
    ORDER BY lm.`event_timestamp`, HEX(p.`package_id`)
    LIMIT v_batch_size;

    SELECT COUNT(*)
    INTO v_candidate_count
    FROM `pkg_fm_stage_candidates`
    WHERE `run_id` = v_run_id;

    INSERT INTO `pkg_fm_stage_unresolved` (
        `run_id`,
        `package_id`,
        `service_type_name`,
        `destination_facility_id`,
        `destination_facility_type_name`,
        `latest_movement_id`,
        `latest_event_timestamp`,
        `reason_code`,
        `reason_detail`
    )
    SELECT
        c.`run_id`,
        c.`package_id`,
        c.`service_type_name`,
        c.`planned_destination_facility_id`,
        c.`destination_facility_type_name`,
        c.`latest_movement_id`,
        c.`latest_event_timestamp`,
        'invalid_destination_facility_type',
        'Destination facility type could not be resolved for the planned destination facility.'
    FROM `pkg_fm_stage_candidates` c
    WHERE c.`run_id` = v_run_id
      AND c.`destination_facility_type_id` IS NULL;

    INSERT INTO `pkg_fm_stage_candidate_facilities` (
        `run_id`,
        `facility_id`,
        `facility_type_id`
    )
    SELECT DISTINCT
        c.`run_id`,
        c.`planned_destination_facility_id`,
        c.`destination_facility_type_id`
    FROM `pkg_fm_stage_candidates` c
    WHERE c.`run_id` = v_run_id
      AND c.`planned_destination_facility_id` IS NOT NULL
      AND c.`destination_facility_type_id` IS NOT NULL;

    INSERT INTO `pkg_fm_stage_employee_pool` (
        `run_id`,
        `facility_id`,
        `department_type_id`,
        `employee_id`,
        `employee_rank`,
        `employee_count`
    )
    SELECT
        v_run_id,
        x.`facility_id`,
        x.`department_type_id`,
        x.`employee_id`,
        x.`employee_rank`,
        x.`employee_count`
    FROM (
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
        FROM `pkg_fm_stage_candidate_facilities` cf
        JOIN `departments` d
            ON d.`facility_id` = cf.`facility_id`
        JOIN `employee` e
            ON e.`department_id` = d.`department_id`
        WHERE cf.`run_id` = v_run_id
    ) x;

    INSERT INTO `pkg_fm_stage_employee_counts` (
        `run_id`,
        `facility_id`,
        `department_type_id`,
        `employee_count`
    )
    SELECT
        v_run_id,
        ep.`facility_id`,
        ep.`department_type_id`,
        MAX(ep.`employee_count`)
    FROM `pkg_fm_stage_employee_pool` ep
    WHERE ep.`run_id` = v_run_id
    GROUP BY ep.`facility_id`, ep.`department_type_id`;

    INSERT INTO `pkg_fm_stage_sequence_times` (
        `run_id`,
        `package_id`,
        `latest_event_timestamp`,
        `row1_timestamp`,
        `row2_timestamp`
    )
    SELECT
        c.`run_id`,
        c.`package_id`,
        c.`latest_event_timestamp`,
        COALESCE(
            c.`existing_row1_timestamp`,
            c.`latest_event_timestamp` + INTERVAL CASE c.`service_type_name`
                WHEN 'Delivery' THEN 30 + MOD(c.`seed_a`, 691)
                WHEN 'Pickup' THEN 15 + MOD(c.`seed_a`, 166)
                WHEN 'SmartLocker' THEN 30 + MOD(c.`seed_a`, 331)
                ELSE 1
            END MINUTE
        ),
        COALESCE(
            c.`existing_row1_timestamp`,
            c.`latest_event_timestamp` + INTERVAL CASE c.`service_type_name`
                WHEN 'Delivery' THEN 30 + MOD(c.`seed_a`, 691)
                WHEN 'Pickup' THEN 15 + MOD(c.`seed_a`, 166)
                WHEN 'SmartLocker' THEN 30 + MOD(c.`seed_a`, 331)
                ELSE 1
            END MINUTE
        ) + INTERVAL CASE c.`service_type_name`
            WHEN 'Delivery' THEN 60 + MOD(c.`seed_c`, 541)
            WHEN 'Pickup' THEN 120 + MOD(c.`seed_c`, 9961)
            WHEN 'SmartLocker' THEN 60 + MOD(c.`seed_c`, 7141)
            ELSE 1
        END MINUTE
    FROM `pkg_fm_stage_candidates` c
    WHERE c.`run_id` = v_run_id;

    INSERT INTO `pkg_fm_stage_generated` (
        `run_id`,
        `package_id`,
        `movement_sequence`,
        `package_flow_type_id`,
        `package_flow_type_name`,
        `service_type_id`,
        `service_type_name`,
        `destination_facility_type_id`,
        `destination_facility_type_name`,
        `latest_movement_id`,
        `latest_event_timestamp`,
        `planned_destination_facility_id`,
        `package_movement_event_type_id`,
        `event_type_name`,
        `package_status_id`,
        `package_status_name`,
        `facility_id`,
        `from_facility_id`,
        `to_facility_id`,
        `processed_by_employee_id`,
        `requires_employee`,
        `required_department_type_id`,
        `employee_pool_count`,
        `planned_event_timestamp`,
        `movement_note`,
        `final_package_status_id`,
        `final_package_status_name`,
        `validation_error`
    )
    SELECT
        c.`run_id`,
        c.`package_id`,
        1,
        c.`package_flow_type_id`,
        c.`package_flow_type_name`,
        c.`service_type_id`,
        c.`service_type_name`,
        c.`destination_facility_type_id`,
        c.`destination_facility_type_name`,
        c.`latest_movement_id`,
        c.`latest_event_timestamp`,
        c.`planned_destination_facility_id`,
        sem.`row1_event_type_id`,
        sem.`row1_event_type_name`,
        sem.`row1_status_id`,
        sem.`row1_status_name`,
        CASE
            WHEN COALESCE(pmfr.`requires_facility_id`, 0) = 1 THEN c.`planned_destination_facility_id`
            ELSE NULL
        END,
        CASE
            WHEN COALESCE(pmfr.`requires_from_facility_id`, 0) = 1 THEN c.`planned_destination_facility_id`
            ELSE NULL
        END,
        NULL,
        ep.`employee_id`,
        sr.`requires_employee`,
        sr.`required_department_type_id`,
        ec.`employee_count`,
        stg.`row1_timestamp`,
        CONCAT('Final-mile backfill: sequence 1 of 2 - ', sem.`row1_event_type_name`),
        sem.`final_status_id`,
        sem.`final_status_name`,
        CASE
            WHEN c.`destination_facility_type_id` IS NULL THEN 'invalid_destination_facility_type'
            WHEN sem.`service_type_id` IS NULL THEN 'missing_service_event_mapping'
            WHEN sem.`row1_event_type_id` IS NULL THEN 'missing_row1_event_type'
            WHEN sem.`row1_status_id` IS NULL THEN 'missing_intermediate_status'
            WHEN pmfr.`package_movement_event_type_id` IS NULL THEN 'missing_field_rule'
            WHEN COALESCE(pmfr.`requires_to_facility_id`, 0) = 1 THEN 'final_mile_event_requires_to_facility'
            WHEN sr.`package_flow_type_id` IS NULL THEN 'missing_staffing_rule_row1'
            WHEN COALESCE(sr.`requires_employee`, 0) = 1 AND ep.`employee_id` IS NULL THEN 'missing_required_employee_row1'
            WHEN c.`existing_row1_timestamp` IS NOT NULL THEN 'partial_final_mile_state'
            ELSE NULL
        END
    FROM `pkg_fm_stage_candidates` c
    LEFT JOIN `pkg_fm_stage_service_event_map` sem
        ON sem.`run_id` = c.`run_id`
       AND sem.`service_type_id` = c.`service_type_id`
    LEFT JOIN `pkg_fm_stage_sequence_times` stg
        ON stg.`run_id` = c.`run_id`
       AND stg.`package_id` = c.`package_id`
    LEFT JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = sem.`row1_event_type_id`
    LEFT JOIN `package_movement_staffing_rule` sr
        ON sr.`package_flow_type_id` = c.`package_flow_type_id`
       AND sr.`package_movement_event_type_id` = sem.`row1_event_type_id`
       AND sr.`facility_type_id` = c.`destination_facility_type_id`
    LEFT JOIN `pkg_fm_stage_employee_counts` ec
        ON ec.`run_id` = c.`run_id`
       AND ec.`facility_id` = c.`planned_destination_facility_id`
       AND ec.`department_type_id` <=> sr.`required_department_type_id`
    LEFT JOIN `pkg_fm_stage_employee_pool` ep
        ON ep.`run_id` = c.`run_id`
       AND ep.`facility_id` = c.`planned_destination_facility_id`
       AND ep.`department_type_id` <=> sr.`required_department_type_id`
       AND ep.`employee_rank` = CASE
            WHEN COALESCE(sr.`requires_employee`, 0) = 1 AND COALESCE(ec.`employee_count`, 0) > 0
                THEN 1 + MOD(c.`seed_b`, ec.`employee_count`)
            ELSE NULL
       END
    WHERE c.`run_id` = v_run_id
      AND c.`existing_row2_timestamp` IS NULL
      AND c.`existing_row1_timestamp` IS NULL;

    INSERT INTO `pkg_fm_stage_generated` (
        `run_id`,
        `package_id`,
        `movement_sequence`,
        `package_flow_type_id`,
        `package_flow_type_name`,
        `service_type_id`,
        `service_type_name`,
        `destination_facility_type_id`,
        `destination_facility_type_name`,
        `latest_movement_id`,
        `latest_event_timestamp`,
        `planned_destination_facility_id`,
        `package_movement_event_type_id`,
        `event_type_name`,
        `package_status_id`,
        `package_status_name`,
        `facility_id`,
        `from_facility_id`,
        `to_facility_id`,
        `processed_by_employee_id`,
        `requires_employee`,
        `required_department_type_id`,
        `employee_pool_count`,
        `planned_event_timestamp`,
        `movement_note`,
        `final_package_status_id`,
        `final_package_status_name`,
        `validation_error`
    )
    SELECT
        c.`run_id`,
        c.`package_id`,
        2,
        c.`package_flow_type_id`,
        c.`package_flow_type_name`,
        c.`service_type_id`,
        c.`service_type_name`,
        c.`destination_facility_type_id`,
        c.`destination_facility_type_name`,
        c.`latest_movement_id`,
        c.`latest_event_timestamp`,
        c.`planned_destination_facility_id`,
        sem.`row2_event_type_id`,
        sem.`row2_event_type_name`,
        sem.`row2_status_id`,
        sem.`row2_status_name`,
        CASE
            WHEN COALESCE(pmfr.`requires_facility_id`, 0) = 1 THEN c.`planned_destination_facility_id`
            ELSE NULL
        END,
        CASE
            WHEN COALESCE(pmfr.`requires_from_facility_id`, 0) = 1 THEN c.`planned_destination_facility_id`
            ELSE NULL
        END,
        NULL,
        ep.`employee_id`,
        sr.`requires_employee`,
        sr.`required_department_type_id`,
        ec.`employee_count`,
        stg.`row2_timestamp`,
        CONCAT('Final-mile backfill: sequence 2 of 2 - ', sem.`row2_event_type_name`),
        sem.`final_status_id`,
        sem.`final_status_name`,
        CASE
            WHEN c.`destination_facility_type_id` IS NULL THEN 'invalid_destination_facility_type'
            WHEN sem.`service_type_id` IS NULL THEN 'missing_service_event_mapping'
            WHEN sem.`row2_event_type_id` IS NULL THEN 'missing_row2_event_type'
            WHEN sem.`row2_status_id` IS NULL THEN 'missing_final_status'
            WHEN pmfr.`package_movement_event_type_id` IS NULL THEN 'missing_field_rule'
            WHEN COALESCE(pmfr.`requires_to_facility_id`, 0) = 1 THEN 'final_mile_event_requires_to_facility'
            WHEN sr.`package_flow_type_id` IS NULL THEN 'missing_staffing_rule_row2'
            WHEN COALESCE(sr.`requires_employee`, 0) = 1 AND ep.`employee_id` IS NULL THEN 'missing_required_employee_row2'
            WHEN c.`existing_row1_timestamp` IS NOT NULL
                 AND c.`existing_row1_timestamp` <= c.`latest_event_timestamp`
                THEN 'partial_final_mile_state'
            WHEN c.`existing_row2_timestamp` IS NOT NULL THEN 'already_has_final_movement'
            ELSE NULL
        END
    FROM `pkg_fm_stage_candidates` c
    LEFT JOIN `pkg_fm_stage_service_event_map` sem
        ON sem.`run_id` = c.`run_id`
       AND sem.`service_type_id` = c.`service_type_id`
    LEFT JOIN `pkg_fm_stage_sequence_times` stg
        ON stg.`run_id` = c.`run_id`
       AND stg.`package_id` = c.`package_id`
    LEFT JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = sem.`row2_event_type_id`
    LEFT JOIN `package_movement_staffing_rule` sr
        ON sr.`package_flow_type_id` = c.`package_flow_type_id`
       AND sr.`package_movement_event_type_id` = sem.`row2_event_type_id`
       AND sr.`facility_type_id` = c.`destination_facility_type_id`
    LEFT JOIN `pkg_fm_stage_employee_counts` ec
        ON ec.`run_id` = c.`run_id`
       AND ec.`facility_id` = c.`planned_destination_facility_id`
       AND ec.`department_type_id` <=> sr.`required_department_type_id`
    LEFT JOIN `pkg_fm_stage_employee_pool` ep
        ON ep.`run_id` = c.`run_id`
       AND ep.`facility_id` = c.`planned_destination_facility_id`
       AND ep.`department_type_id` <=> sr.`required_department_type_id`
       AND ep.`employee_rank` = CASE
            WHEN COALESCE(sr.`requires_employee`, 0) = 1 AND COALESCE(ec.`employee_count`, 0) > 0
                THEN 1 + MOD(c.`seed_a` + c.`seed_b`, ec.`employee_count`)
            ELSE NULL
       END
    WHERE c.`run_id` = v_run_id
      AND c.`existing_row2_timestamp` IS NULL;

    UPDATE `pkg_fm_stage_generated` g
    LEFT JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = g.`package_movement_event_type_id`
    SET g.`validation_error` = 'missing_field_rule'
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IS NULL
      AND pmfr.`package_movement_event_type_id` IS NULL;

    UPDATE `pkg_fm_stage_generated` g
    JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = g.`package_movement_event_type_id`
    SET g.`validation_error` = 'final_mile_event_requires_to_facility'
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IS NULL
      AND pmfr.`requires_to_facility_id` = 1;

    UPDATE `pkg_fm_stage_generated` g
    JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = g.`package_movement_event_type_id`
    SET g.`validation_error` = 'missing_required_facility_id'
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IS NULL
      AND pmfr.`requires_facility_id` = 1
      AND g.`facility_id` IS NULL;

    UPDATE `pkg_fm_stage_generated` g
    JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = g.`package_movement_event_type_id`
    SET g.`validation_error` = 'missing_required_from_facility_id'
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IS NULL
      AND pmfr.`requires_from_facility_id` = 1
      AND g.`from_facility_id` IS NULL;

    UPDATE `pkg_fm_stage_generated` g
    JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = g.`package_movement_event_type_id`
    SET g.`validation_error` = 'missing_required_to_facility_id'
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IS NULL
      AND pmfr.`requires_to_facility_id` = 1
      AND g.`to_facility_id` IS NULL;

    UPDATE `pkg_fm_stage_generated` g
    JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = g.`package_movement_event_type_id`
    SET g.`validation_error` = 'from_facility_not_allowed'
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IS NULL
      AND pmfr.`allows_from_facility_id` = 0
      AND g.`from_facility_id` IS NOT NULL;

    UPDATE `pkg_fm_stage_generated` g
    JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = g.`package_movement_event_type_id`
    SET g.`validation_error` = 'to_facility_not_allowed'
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IS NULL
      AND pmfr.`allows_to_facility_id` = 0
      AND g.`to_facility_id` IS NOT NULL;

    UPDATE `pkg_fm_stage_generated` g
    JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = g.`package_movement_event_type_id`
    SET g.`validation_error` = 'facility_id_must_equal_from_facility_id'
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IS NULL
      AND pmfr.`facility_id_must_equal_from_facility_id` = 1
      AND (
          g.`facility_id` IS NULL
          OR g.`from_facility_id` IS NULL
          OR g.`facility_id` <> g.`from_facility_id`
      );

    UPDATE `pkg_fm_stage_generated` g
    JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = g.`package_movement_event_type_id`
    SET g.`validation_error` = 'facility_id_must_equal_to_facility_id'
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IS NULL
      AND pmfr.`facility_id_must_equal_to_facility_id` = 1
      AND (
          g.`facility_id` IS NULL
          OR g.`to_facility_id` IS NULL
          OR g.`facility_id` <> g.`to_facility_id`
      );

    UPDATE `pkg_fm_stage_generated` g
    JOIN `pkg_fm_stage_sequence_times` stg
        ON stg.`run_id` = g.`run_id`
       AND stg.`package_id` = g.`package_id`
    SET g.`validation_error` = 'timestamp_generation_error'
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IS NULL
      AND (
          stg.`row1_timestamp` <= stg.`latest_event_timestamp`
          OR stg.`row2_timestamp` <= stg.`row1_timestamp`
          OR g.`planned_event_timestamp` <= g.`latest_event_timestamp`
      );

    INSERT INTO `pkg_fm_stage_unresolved` (
        `run_id`,
        `package_id`,
        `service_type_name`,
        `destination_facility_id`,
        `destination_facility_type_name`,
        `latest_movement_id`,
        `latest_event_timestamp`,
        `reason_code`,
        `reason_detail`
    )
    SELECT DISTINCT
        g.`run_id`,
        g.`package_id`,
        g.`service_type_name`,
        g.`planned_destination_facility_id`,
        g.`destination_facility_type_name`,
        g.`latest_movement_id`,
        g.`latest_event_timestamp`,
        g.`validation_error`,
        CASE g.`validation_error`
            WHEN 'invalid_destination_facility_type' THEN 'Destination facility type could not be resolved.'
            WHEN 'missing_service_event_mapping' THEN 'Service type could not be mapped to both required final-mile events.'
            WHEN 'missing_row1_event_type' THEN 'The row1 event lookup is missing.'
            WHEN 'missing_row2_event_type' THEN 'The row2 event lookup is missing.'
            WHEN 'missing_intermediate_status' THEN 'The row1 package status lookup is missing.'
            WHEN 'missing_final_status' THEN 'The row2 package status lookup is missing.'
            WHEN 'missing_field_rule' THEN 'No package_movement_field_rule row exists for this final-mile event type.'
            WHEN 'final_mile_event_requires_to_facility' THEN 'The field rule requires to_facility_id for a final-mile event, so the row was not generated.'
            WHEN 'missing_staffing_rule_row1' THEN 'No row1 staffing rule exists for the package flow, event, and destination facility type.'
            WHEN 'missing_staffing_rule_row2' THEN 'No row2 staffing rule exists for the package flow, event, and destination facility type.'
            WHEN 'missing_required_employee_row1' THEN 'Row1 requires an employee, but no eligible destination-facility employee matched the required department.'
            WHEN 'missing_required_employee_row2' THEN 'Row2 requires an employee, but no eligible destination-facility employee matched the required department.'
            WHEN 'partial_final_mile_state' THEN 'A row1 final-mile movement already exists in a way that cannot be safely advanced without duplicating history.'
            WHEN 'already_has_final_movement' THEN 'A completion event already exists for this package.'
            WHEN 'missing_required_facility_id' THEN 'The field rule requires facility_id, but no valid destination facility value was available.'
            WHEN 'missing_required_from_facility_id' THEN 'The field rule requires from_facility_id, but it could not be populated.'
            WHEN 'missing_required_to_facility_id' THEN 'The field rule requires to_facility_id, but final-mile logic does not infer one.'
            WHEN 'from_facility_not_allowed' THEN 'from_facility_id was populated for an event type that does not allow it.'
            WHEN 'to_facility_not_allowed' THEN 'to_facility_id was populated for an event type that does not allow it.'
            WHEN 'facility_id_must_equal_from_facility_id' THEN 'facility_id must equal from_facility_id for this event type.'
            WHEN 'facility_id_must_equal_to_facility_id' THEN 'facility_id must equal to_facility_id for this event type.'
            WHEN 'timestamp_generation_error' THEN 'Generated timestamps are not strictly increasing after the latest destination sort.'
            ELSE 'Unspecified validation issue.'
        END
    FROM `pkg_fm_stage_generated` g
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IS NOT NULL;

    SELECT COUNT(*)
    INTO v_unresolved_count
    FROM (
        SELECT DISTINCT u.`package_id`
        FROM `pkg_fm_stage_unresolved` u
        WHERE u.`run_id` = v_run_id
    ) unresolved_packages;

    SELECT COUNT(*)
    INTO v_generated_count
    FROM `pkg_fm_stage_generated`
    WHERE `run_id` = v_run_id;

    START TRANSACTION;

    INSERT INTO `pkg_final_mile_backfill_unresolved` (
        `package_id`,
        `service_type_name`,
        `destination_facility_id`,
        `destination_facility_type_name`,
        `latest_movement_id`,
        `latest_event_timestamp`,
        `reason_code`,
        `reason_detail`,
        `first_seen_at`,
        `last_seen_at`,
        `resolved_at`,
        `attempt_count`
    )
    SELECT
        u.`package_id`,
        u.`service_type_name`,
        u.`destination_facility_id`,
        u.`destination_facility_type_name`,
        u.`latest_movement_id`,
        u.`latest_event_timestamp`,
        u.`reason_code`,
        u.`reason_detail`,
        CURRENT_TIMESTAMP,
        CURRENT_TIMESTAMP,
        NULL,
        1
    FROM `pkg_fm_stage_unresolved` u
    WHERE u.`run_id` = v_run_id
    ON DUPLICATE KEY UPDATE
        `service_type_name` = VALUES(`service_type_name`),
        `destination_facility_id` = VALUES(`destination_facility_id`),
        `destination_facility_type_name` = VALUES(`destination_facility_type_name`),
        `latest_movement_id` = VALUES(`latest_movement_id`),
        `latest_event_timestamp` = VALUES(`latest_event_timestamp`),
        `reason_detail` = VALUES(`reason_detail`),
        `last_seen_at` = CURRENT_TIMESTAMP,
        `resolved_at` = NULL,
        `attempt_count` = `attempt_count` + 1;

    SET @skip_transportation_recalc_during_simulation := 1;

    INSERT INTO `package_movement` (
        `package_id`,
        `package_movement_event_type_id`,
        `package_status_id`,
        `facility_id`,
        `from_facility_id`,
        `to_facility_id`,
        `processed_by_employee_id`,
        `event_timestamp`,
        `movement_note`
    )
    SELECT
        g.`package_id`,
        g.`package_movement_event_type_id`,
        g.`package_status_id`,
        g.`facility_id`,
        g.`from_facility_id`,
        g.`to_facility_id`,
        g.`processed_by_employee_id`,
        g.`planned_event_timestamp`,
        g.`movement_note`
    FROM `pkg_fm_stage_generated` g
    WHERE g.`run_id` = v_run_id
      AND g.`movement_sequence` = 1
      AND g.`validation_error` IS NULL
      AND NOT EXISTS (
          SELECT 1
          FROM `package_movement` pm_existing
          WHERE pm_existing.`package_id` = g.`package_id`
            AND pm_existing.`package_movement_event_type_id` = g.`package_movement_event_type_id`
      )
    ORDER BY HEX(g.`package_id`);

    SET v_inserted_row1_count := ROW_COUNT();

    INSERT INTO `package_movement` (
        `package_id`,
        `package_movement_event_type_id`,
        `package_status_id`,
        `facility_id`,
        `from_facility_id`,
        `to_facility_id`,
        `processed_by_employee_id`,
        `event_timestamp`,
        `movement_note`
    )
    SELECT
        g.`package_id`,
        g.`package_movement_event_type_id`,
        g.`package_status_id`,
        g.`facility_id`,
        g.`from_facility_id`,
        g.`to_facility_id`,
        g.`processed_by_employee_id`,
        g.`planned_event_timestamp`,
        g.`movement_note`
    FROM `pkg_fm_stage_generated` g
    JOIN `pkg_fm_stage_candidates` c
        ON c.`run_id` = g.`run_id`
       AND c.`package_id` = g.`package_id`
    WHERE g.`run_id` = v_run_id
      AND g.`movement_sequence` = 2
      AND g.`validation_error` IS NULL
      AND EXISTS (
          SELECT 1
          FROM `package_movement` pm_row1
          WHERE pm_row1.`package_id` = g.`package_id`
            AND pm_row1.`package_movement_event_type_id` = c.`row1_event_type_id`
      )
      AND NOT EXISTS (
          SELECT 1
          FROM `package_movement` pm_existing
          WHERE pm_existing.`package_id` = g.`package_id`
            AND pm_existing.`package_movement_event_type_id` = g.`package_movement_event_type_id`
      )
    ORDER BY HEX(g.`package_id`);

    SET v_inserted_row2_count := ROW_COUNT();
    SET @skip_transportation_recalc_during_simulation := v_old_skip_transport_recalc;

    INSERT INTO `pkg_fm_stage_completed_packages` (
        `run_id`,
        `package_id`,
        `final_package_status_id`,
        `final_package_status_name`
    )
    SELECT
        g.`run_id`,
        g.`package_id`,
        g.`final_package_status_id`,
        g.`final_package_status_name`
    FROM `pkg_fm_stage_generated` g
    JOIN `package_movement` pm
        ON pm.`package_id` = g.`package_id`
       AND pm.`package_movement_event_type_id` = g.`package_movement_event_type_id`
       AND pm.`event_timestamp` = g.`planned_event_timestamp`
       AND pm.`movement_note` = g.`movement_note`
    WHERE g.`run_id` = v_run_id
      AND g.`movement_sequence` = 2
      AND g.`validation_error` IS NULL;

    SELECT COUNT(*)
    INTO v_completed_count
    FROM `pkg_fm_stage_completed_packages`
    WHERE `run_id` = v_run_id;

    UPDATE `package` p
    JOIN `pkg_fm_stage_completed_packages` cp
        ON cp.`run_id` = v_run_id
       AND cp.`package_id` = p.`package_id`
    SET p.`package_status_id` = cp.`final_package_status_id`
    WHERE p.`package_status_id` <> cp.`final_package_status_id`;

    SET v_updated_count := ROW_COUNT();

    UPDATE `pkg_final_mile_backfill_unresolved` u
    JOIN `pkg_fm_stage_completed_packages` cp
        ON cp.`run_id` = v_run_id
       AND cp.`package_id` = u.`package_id`
    SET u.`resolved_at` = CURRENT_TIMESTAMP
    WHERE u.`resolved_at` IS NULL;

    COMMIT;

    SELECT COUNT(*)
    INTO v_remaining_sorted_at_destination_count
    FROM `package` p
    JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    JOIN `package_status` ps
        ON ps.`package_status_id` = p.`package_status_id`
    JOIN `package_route_plan` prp
        ON prp.`package_id` = p.`package_id`
    JOIN `package_movement` lm
        ON lm.`package_movement_id` = (
            SELECT pm2.`package_movement_id`
            FROM `package_movement` pm2
            WHERE pm2.`package_id` = p.`package_id`
            ORDER BY pm2.`event_timestamp` DESC, pm2.`package_movement_id` DESC
            LIMIT 1
        )
    JOIN `package_movement_event_type` lmet
        ON lmet.`package_movement_event_type_id` = lm.`package_movement_event_type_id`
    WHERE st.`service_type_name` IN ('Delivery', 'Pickup', 'SmartLocker')
      AND ps.`is_final_status` = 0
      AND lmet.`event_type_name` = 'Sorted At Facility'
      AND lm.`facility_id` = prp.`planned_destination_facility_id`
      AND NOT EXISTS (
          SELECT 1
          FROM `package_movement` pm_hist
          JOIN `package_movement_event_type` met_hist
              ON met_hist.`package_movement_event_type_id` = pm_hist.`package_movement_event_type_id`
          WHERE pm_hist.`package_id` = p.`package_id`
            AND met_hist.`event_type_name` IN (
                'Delivered',
                'Picked Up By Customer',
                'Retrieved From SmartLocker',
                'Returned',
                'Cancelled'
            )
      );

    SELECT
        v_run_id AS `run_id`,
        v_candidate_count AS `candidates_staged`,
        v_unresolved_count AS `unresolved_this_batch`,
        v_generated_count AS `generated_movement_rows`,
        v_inserted_row1_count AS `inserted_row1_count`,
        v_inserted_row2_count AS `inserted_row2_count`,
        v_completed_count AS `packages_completed_this_batch`,
        v_updated_count AS `package_status_rows_changed_by_explicit_update`,
        v_remaining_sorted_at_destination_count AS `remaining_sorted_at_destination_count`;

    SELECT
        u.`reason_code`,
        COUNT(*) AS `package_count`
    FROM `pkg_fm_stage_unresolved` u
    WHERE u.`run_id` = v_run_id
    GROUP BY u.`reason_code`
    ORDER BY `package_count` DESC, u.`reason_code`;

    SELECT
        u.`reason_code`,
        COUNT(*) AS `active_unresolved_count`,
        MIN(u.`first_seen_at`) AS `oldest_first_seen_at`,
        MAX(u.`last_seen_at`) AS `newest_last_seen_at`
    FROM `pkg_final_mile_backfill_unresolved` u
    WHERE u.`resolved_at` IS NULL
    GROUP BY u.`reason_code`
    ORDER BY `active_unresolved_count` DESC, u.`reason_code`;

    SELECT
        st.`service_type_name`,
        lmet.`event_type_name` AS `latest_event_type_name`,
        COUNT(*) AS `package_count`
    FROM `package` p
    JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    JOIN `package_movement` lm
        ON lm.`package_movement_id` = (
            SELECT pm2.`package_movement_id`
            FROM `package_movement` pm2
            WHERE pm2.`package_id` = p.`package_id`
            ORDER BY pm2.`event_timestamp` DESC, pm2.`package_movement_id` DESC
            LIMIT 1
        )
    JOIN `package_movement_event_type` lmet
        ON lmet.`package_movement_event_type_id` = lm.`package_movement_event_type_id`
    WHERE st.`service_type_name` IN ('Delivery', 'Pickup', 'SmartLocker')
    GROUP BY st.`service_type_name`, lmet.`event_type_name`
    ORDER BY st.`service_type_name`, lmet.`event_type_name`;

    SELECT
        st.`service_type_name`,
        met.`event_type_name`,
        COUNT(DISTINCT pm.`package_id`) AS `completed_package_count`
    FROM `package_movement` pm
    JOIN `package` p
        ON p.`package_id` = pm.`package_id`
    JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
    WHERE met.`event_type_name` IN (
        'Delivered',
        'Picked Up By Customer',
        'Retrieved From SmartLocker'
    )
    GROUP BY st.`service_type_name`, met.`event_type_name`
    ORDER BY st.`service_type_name`, met.`event_type_name`;

    SELECT
        stg.`package_id`,
        c.`service_type_name`,
        stg.`latest_event_timestamp` AS `destination_sort_timestamp`,
        stg.`row1_timestamp`,
        stg.`row2_timestamp`
    FROM `pkg_fm_stage_sequence_times` stg
    JOIN `pkg_fm_stage_candidates` c
        ON c.`run_id` = stg.`run_id`
       AND c.`package_id` = stg.`package_id`
    WHERE stg.`run_id` = v_run_id
      AND (
          stg.`row1_timestamp` <= stg.`latest_event_timestamp`
          OR stg.`row2_timestamp` <= stg.`row1_timestamp`
      )
    ORDER BY HEX(stg.`package_id`);

    SELECT
        g.`package_id`,
        g.`service_type_name`,
        g.`movement_sequence`,
        g.`event_type_name`,
        g.`required_department_type_id`,
        g.`processed_by_employee_id`
    FROM `pkg_fm_stage_generated` g
    JOIN `package_movement_staffing_rule` sr
        ON sr.`package_flow_type_id` = g.`package_flow_type_id`
       AND sr.`package_movement_event_type_id` = g.`package_movement_event_type_id`
       AND sr.`facility_type_id` = g.`destination_facility_type_id`
    JOIN `package_movement` pm
        ON pm.`package_id` = g.`package_id`
       AND pm.`package_movement_event_type_id` = g.`package_movement_event_type_id`
       AND pm.`event_timestamp` = g.`planned_event_timestamp`
       AND pm.`movement_note` = g.`movement_note`
    WHERE g.`run_id` = v_run_id
      AND sr.`requires_employee` = 1
      AND g.`processed_by_employee_id` IS NULL
    ORDER BY HEX(g.`package_id`), g.`movement_sequence`;

    SELECT
        pm.`package_id`,
        met.`event_type_name`,
        COUNT(*) AS `duplicate_event_count`
    FROM `package_movement` pm
    JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
    WHERE met.`event_type_name` IN (
        'Delivered',
        'Picked Up By Customer',
        'Retrieved From SmartLocker'
    )
    GROUP BY pm.`package_id`, met.`event_type_name`
    HAVING COUNT(*) > 1
    ORDER BY `duplicate_event_count` DESC, met.`event_type_name`, HEX(pm.`package_id`);

    SELECT
        g.`event_type_name`,
        g.`movement_sequence`,
        COUNT(*) AS `count_generated`,
        SUM(CASE WHEN g.`validation_error` IS NULL THEN 1 ELSE 0 END) AS `count_valid`,
        SUM(CASE WHEN g.`validation_error` IS NOT NULL THEN 1 ELSE 0 END) AS `count_invalid`,
        SUM(CASE WHEN g.`validation_error` = 'from_facility_not_allowed' THEN 1 ELSE 0 END) AS `count_from_facility_not_allowed`,
        SUM(CASE WHEN g.`validation_error` = 'to_facility_not_allowed' THEN 1 ELSE 0 END) AS `count_to_facility_not_allowed`,
        SUM(CASE WHEN g.`validation_error` = 'missing_required_facility_id' THEN 1 ELSE 0 END) AS `count_missing_required_facility`,
        SUM(CASE WHEN g.`validation_error` = 'missing_required_from_facility_id' THEN 1 ELSE 0 END) AS `count_missing_required_from_facility`,
        SUM(CASE WHEN g.`validation_error` = 'missing_required_to_facility_id' THEN 1 ELSE 0 END) AS `count_missing_required_to_facility`
    FROM `pkg_fm_stage_generated` g
    WHERE g.`run_id` = v_run_id
    GROUP BY g.`event_type_name`, g.`movement_sequence`
    ORDER BY g.`movement_sequence`, g.`event_type_name`;

    SELECT
        g.`package_id`,
        g.`service_type_name`,
        g.`movement_sequence`,
        g.`event_type_name`,
        g.`facility_id`,
        g.`from_facility_id`,
        g.`to_facility_id`,
        g.`validation_error`
    FROM `pkg_fm_stage_generated` g
    WHERE g.`run_id` = v_run_id
      AND g.`validation_error` IN (
          'missing_field_rule',
          'final_mile_event_requires_to_facility',
          'missing_required_facility_id',
          'missing_required_from_facility_id',
          'missing_required_to_facility_id',
          'from_facility_not_allowed',
          'to_facility_not_allowed',
          'facility_id_must_equal_from_facility_id',
          'facility_id_must_equal_to_facility_id'
      )
    ORDER BY g.`movement_sequence`, g.`event_type_name`, HEX(g.`package_id`)
    LIMIT 100;

    SELECT
        v_run_id AS `run_id`,
        'pkg_fm_stage_service_event_map, pkg_fm_stage_candidates, pkg_fm_stage_candidate_facilities, pkg_fm_stage_employee_pool, pkg_fm_stage_employee_counts, pkg_fm_stage_sequence_times, pkg_fm_stage_generated, pkg_fm_stage_completed_packages, pkg_fm_stage_unresolved' AS `inspect_stage_tables`;

    DELETE FROM `pkg_fm_stage_service_event_map`
    WHERE `created_at` < CURRENT_TIMESTAMP - INTERVAL 7 DAY;
    DELETE FROM `pkg_fm_stage_candidates`
    WHERE `created_at` < CURRENT_TIMESTAMP - INTERVAL 7 DAY;
    DELETE FROM `pkg_fm_stage_candidate_facilities`
    WHERE `created_at` < CURRENT_TIMESTAMP - INTERVAL 7 DAY;
    DELETE FROM `pkg_fm_stage_employee_pool`
    WHERE `created_at` < CURRENT_TIMESTAMP - INTERVAL 7 DAY;
    DELETE FROM `pkg_fm_stage_employee_counts`
    WHERE `created_at` < CURRENT_TIMESTAMP - INTERVAL 7 DAY;
    DELETE FROM `pkg_fm_stage_sequence_times`
    WHERE `created_at` < CURRENT_TIMESTAMP - INTERVAL 7 DAY;
    DELETE FROM `pkg_fm_stage_generated`
    WHERE `created_at` < CURRENT_TIMESTAMP - INTERVAL 7 DAY;
    DELETE FROM `pkg_fm_stage_completed_packages`
    WHERE `created_at` < CURRENT_TIMESTAMP - INTERVAL 7 DAY;
    DELETE FROM `pkg_fm_stage_unresolved`
    WHERE `created_at` < CURRENT_TIMESTAMP - INTERVAL 7 DAY;
END $$

DELIMITER ;

/*
Optional supporting indexes to evaluate before enabling:

-- CREATE INDEX idx_package_movement_pkg_ts_id ON package_movement(package_id, event_timestamp, package_movement_id);
-- CREATE INDEX idx_package_pkg_status_service ON package(package_status_id, service_type_id);
-- CREATE INDEX idx_package_route_plan_pkg_dest ON package_route_plan(package_id, planned_destination_facility_id);
-- CREATE INDEX idx_package_movement_pkg_event ON package_movement(package_id, package_movement_event_type_id);
*/

/*
Example usage:

-- CALL `pkg_backfill_FinalMileServiceMovements`(1000);
-- CALL `pkg_backfill_FinalMileServiceMovements`(5000);
*/
