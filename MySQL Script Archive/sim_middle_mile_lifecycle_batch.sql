USE `postal_bi_system`;

/*
Middle-mile lifecycle simulation batch script for MySQL 8+.
Safe to paste into MySQL Workbench.

This refactor:
  1. Builds one initial latest-package snapshot per batch.
  2. Updates that snapshot incrementally after each simulated phase.
  3. Resolves next-hop facilities through reusable route-context caches.
  4. Applies simulated package_movement rows in deterministic chunks.
  5. Records failed batches with phase/error diagnostics.
  6. Recreates transportation recalculation triggers with a simulation fast path.

Important prerequisite:
  - Historical origin "Sent To Facility" rows must already have valid to_facility_id
    values before this simulation can generate downstream "Arrived At Facility" rows.
*/

/* ------------------------------------------------------------------------- */
/* Simulation control and staging tables                                     */
/* ------------------------------------------------------------------------- */

CREATE TABLE IF NOT EXISTS `sim_lifecycle_batch` (
    `batch_id` BIGINT NOT NULL AUTO_INCREMENT,
    `started_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `ended_at` DATETIME DEFAULT NULL,
    `batch_status` VARCHAR(40) NOT NULL,
    `max_simulated_data_timestamp` DATETIME NOT NULL,
    `recent_month_start` DATE NOT NULL,
    `incident_rate` DECIMAL(10,6) NOT NULL,
    `recent_freeze_rate` DECIMAL(10,6) NOT NULL,
    `max_phases` INT NOT NULL,
    `failed_phase_number` INT DEFAULT NULL,
    `notes` VARCHAR(500) DEFAULT NULL,
    `warning_message` VARCHAR(500) DEFAULT NULL,
    `error_message` VARCHAR(1000) DEFAULT NULL,
    `created_at` TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at` DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`batch_id`),
    KEY `idx_sim_lifecycle_batch_status` (`batch_status`, `started_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `sim_package_latest_snapshot` (
    `batch_id` BIGINT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `latest_package_movement_id` INT DEFAULT NULL,
    `latest_event_type_id` INT DEFAULT NULL,
    `latest_event_type_name` VARCHAR(80) DEFAULT NULL,
    `latest_status_id` INT DEFAULT NULL,
    `latest_status_name` VARCHAR(30) DEFAULT NULL,
    `latest_facility_id` INT DEFAULT NULL,
    `latest_from_facility_id` INT DEFAULT NULL,
    `latest_to_facility_id` INT DEFAULT NULL,
    `latest_event_timestamp` DATETIME DEFAULT NULL,
    `current_facility_id` INT DEFAULT NULL,
    `current_facility_type_id` INT DEFAULT NULL,
    `current_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `package_flow_type_id` INT NOT NULL,
    `package_flow_type_name` VARCHAR(30) NOT NULL,
    `service_type_id` INT DEFAULT NULL,
    `service_type_name` VARCHAR(30) DEFAULT NULL,
    `planned_origin_facility_id` INT DEFAULT NULL,
    `planned_destination_facility_id` INT DEFAULT NULL,
    `destination_facility_type_id` INT DEFAULT NULL,
    `destination_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `is_recent_month` TINYINT(1) NOT NULL DEFAULT 0,
    `is_final_or_excluded` TINYINT(1) NOT NULL DEFAULT 0,
    `exclusion_reason` VARCHAR(255) DEFAULT NULL,
    `created_at` TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at` DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`batch_id`, `package_id`),
    KEY `idx_sim_snapshot_batch_event` (`batch_id`, `latest_event_type_name`, `latest_status_name`),
    KEY `idx_sim_snapshot_batch_recent` (`batch_id`, `is_recent_month`, `is_final_or_excluded`),
    KEY `idx_sim_snapshot_batch_movement` (`batch_id`, `latest_package_movement_id`),
    KEY `idx_sim_snapshot_batch_current_facility` (`batch_id`, `current_facility_id`),
    CONSTRAINT `fk_sim_snapshot_batch`
        FOREIGN KEY (`batch_id`) REFERENCES `sim_lifecycle_batch` (`batch_id`)
        ON DELETE CASCADE ON UPDATE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `sim_package_freeze_plan` (
    `freeze_plan_id` BIGINT NOT NULL AUTO_INCREMENT,
    `batch_id` BIGINT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `freeze_reason` VARCHAR(60) NOT NULL,
    `source_phase_number` INT DEFAULT NULL,
    `frozen_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `freeze_note` VARCHAR(255) DEFAULT NULL,
    PRIMARY KEY (`freeze_plan_id`),
    UNIQUE KEY `uq_sim_package_freeze_plan_batch_package_reason` (`batch_id`, `package_id`, `freeze_reason`),
    KEY `idx_sim_package_freeze_plan_batch_package` (`batch_id`, `package_id`),
    KEY `idx_sim_package_freeze_plan_batch_reason` (`batch_id`, `freeze_reason`),
    CONSTRAINT `fk_sim_package_freeze_plan_batch`
        FOREIGN KEY (`batch_id`) REFERENCES `sim_lifecycle_batch` (`batch_id`)
        ON DELETE CASCADE ON UPDATE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `sim_incident_plan` (
    `incident_plan_id` BIGINT NOT NULL AUTO_INCREMENT,
    `batch_id` BIGINT NOT NULL,
    `phase_number` INT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `source_package_movement_id` INT DEFAULT NULL,
    `planned_incident_type_name` VARCHAR(50) NOT NULL,
    `planned_incident_severity_name` VARCHAR(30) NOT NULL,
    `planned_incident_status_name` VARCHAR(30) NOT NULL,
    `planned_incident_timestamp` DATETIME NOT NULL,
    `planned_facility_id` INT DEFAULT NULL,
    `reported_by_employee_id` INT DEFAULT NULL,
    `resolved_by_employee_id` INT DEFAULT NULL,
    `incident_description` VARCHAR(255) DEFAULT NULL,
    `resolution_note` VARCHAR(255) DEFAULT NULL,
    `refund_requested` TINYINT(1) NOT NULL DEFAULT 0,
    `planned_refund_status` VARCHAR(20) DEFAULT NULL,
    `plan_status` VARCHAR(20) NOT NULL DEFAULT 'PLANNED',
    `validation_error` VARCHAR(255) DEFAULT NULL,
    `applied_incident_id` INT DEFAULT NULL,
    `applied_refund_id` INT DEFAULT NULL,
    `created_at` TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`incident_plan_id`),
    UNIQUE KEY `uq_sim_incident_plan_batch_package` (`batch_id`, `package_id`),
    KEY `idx_sim_incident_plan_batch_phase` (`batch_id`, `phase_number`, `plan_status`),
    CONSTRAINT `fk_sim_incident_plan_batch`
        FOREIGN KEY (`batch_id`) REFERENCES `sim_lifecycle_batch` (`batch_id`)
        ON DELETE CASCADE ON UPDATE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `sim_package_movement_plan` (
    `movement_plan_id` BIGINT NOT NULL AUTO_INCREMENT,
    `batch_id` BIGINT NOT NULL,
    `phase_number` INT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `planned_event_type_id` INT DEFAULT NULL,
    `planned_event_type_name` VARCHAR(80) NOT NULL,
    `planned_status_id` INT DEFAULT NULL,
    `planned_status_name` VARCHAR(30) NOT NULL,
    `planned_facility_id` INT DEFAULT NULL,
    `planned_from_facility_id` INT DEFAULT NULL,
    `planned_to_facility_id` INT DEFAULT NULL,
    `planned_employee_id` INT DEFAULT NULL,
    `planned_event_timestamp` DATETIME NOT NULL,
    `expected_event_timestamp` DATETIME DEFAULT NULL,
    `delay_minutes` INT DEFAULT NULL,
    `delay_reason` VARCHAR(100) DEFAULT NULL,
    `movement_note` VARCHAR(500) DEFAULT NULL,
    `plan_status` VARCHAR(20) NOT NULL DEFAULT 'PLANNED',
    `validation_error` VARCHAR(255) DEFAULT NULL,
    `route_context_hash` VARCHAR(64) DEFAULT NULL,
    `route_decision` VARCHAR(120) DEFAULT NULL,
    `chunk_sequence` BIGINT DEFAULT NULL,
    `applied_package_movement_id` INT DEFAULT NULL,
    `created_at` TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at` DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`movement_plan_id`),
    UNIQUE KEY `uq_sim_package_movement_plan_batch_phase_package` (`batch_id`, `phase_number`, `package_id`),
    KEY `idx_sim_package_movement_plan_batch_phase_status` (`batch_id`, `phase_number`, `plan_status`, `movement_plan_id`),
    KEY `idx_sim_package_movement_plan_batch_error` (`batch_id`, `validation_error`),
    CONSTRAINT `fk_sim_package_movement_plan_batch`
        FOREIGN KEY (`batch_id`) REFERENCES `sim_lifecycle_batch` (`batch_id`)
        ON DELETE CASCADE ON UPDATE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `sim_next_facility_cache` (
    `next_facility_cache_id` BIGINT NOT NULL AUTO_INCREMENT,
    `batch_id` BIGINT NOT NULL,
    `phase_number` INT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `route_context_hash` VARCHAR(64) NOT NULL,
    `package_flow_type_name` VARCHAR(30) NOT NULL,
    `current_facility_id` INT NOT NULL,
    `current_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `planned_destination_facility_id` INT NOT NULL,
    `planned_destination_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `selected_to_facility_id` INT DEFAULT NULL,
    `selected_to_facility_type_name` VARCHAR(80) DEFAULT NULL,
    `route_decision` VARCHAR(120) DEFAULT NULL,
    `validation_status` VARCHAR(20) NOT NULL DEFAULT 'PENDING',
    `validation_error` VARCHAR(255) DEFAULT NULL,
    `created_at` TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`next_facility_cache_id`),
    UNIQUE KEY `uq_sim_next_facility_cache_batch_phase_package` (`batch_id`, `phase_number`, `package_id`),
    KEY `idx_sim_next_facility_cache_context` (`batch_id`, `phase_number`, `route_context_hash`),
    KEY `idx_sim_next_facility_cache_status` (`batch_id`, `phase_number`, `validation_status`),
    CONSTRAINT `fk_sim_next_facility_cache_batch`
        FOREIGN KEY (`batch_id`) REFERENCES `sim_lifecycle_batch` (`batch_id`)
        ON DELETE CASCADE ON UPDATE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

DELIMITER $$

/* ------------------------------------------------------------------------- */
/* Trigger fast paths for transportation recalculation during simulation.    */
/* ------------------------------------------------------------------------- */

DROP TRIGGER IF EXISTS `afterInsertPackageMovementRecalculateTransportationCost` $$
CREATE TRIGGER `afterInsertPackageMovementRecalculateTransportationCost`
AFTER INSERT ON `package_movement`
FOR EACH ROW
trigger_body: BEGIN
    DECLARE v_has_shipping_cost INT DEFAULT 0;
    DECLARE v_transportation_cost DECIMAL(12,2);

    IF COALESCE(@skip_transportation_recalc_during_simulation, 0) = 1 THEN
        LEAVE trigger_body;
    END IF;

    SELECT COUNT(*)
    INTO v_has_shipping_cost
    FROM `shipping_cost` sc
    WHERE sc.`package_id` = NEW.`package_id`;

    IF v_has_shipping_cost > 0 THEN
        CALL `CalculateTransporation`(NEW.`package_id`, v_transportation_cost);
    END IF;
END $$

DROP TRIGGER IF EXISTS `afterUpdatePackageMovementRecalculateTransportationCost` $$
CREATE TRIGGER `afterUpdatePackageMovementRecalculateTransportationCost`
AFTER UPDATE ON `package_movement`
FOR EACH ROW
trigger_body: BEGIN
    DECLARE v_has_new_shipping_cost INT DEFAULT 0;
    DECLARE v_has_old_shipping_cost INT DEFAULT 0;
    DECLARE v_transportation_cost DECIMAL(12,2);

    IF COALESCE(@skip_transportation_recalc_during_simulation, 0) = 1 THEN
        LEAVE trigger_body;
    END IF;

    SELECT COUNT(*)
    INTO v_has_new_shipping_cost
    FROM `shipping_cost` sc
    WHERE sc.`package_id` = NEW.`package_id`;

    IF v_has_new_shipping_cost > 0 THEN
        CALL `CalculateTransporation`(NEW.`package_id`, v_transportation_cost);
    END IF;

    IF OLD.`package_id` <> NEW.`package_id` THEN
        SELECT COUNT(*)
        INTO v_has_old_shipping_cost
        FROM `shipping_cost` sc
        WHERE sc.`package_id` = OLD.`package_id`;

        IF v_has_old_shipping_cost > 0 THEN
            CALL `CalculateTransporation`(OLD.`package_id`, v_transportation_cost);
        END IF;
    END IF;
END $$

DROP TRIGGER IF EXISTS `afterDeletePackageMovementRecalculateTransportationCost` $$
CREATE TRIGGER `afterDeletePackageMovementRecalculateTransportationCost`
AFTER DELETE ON `package_movement`
FOR EACH ROW
trigger_body: BEGIN
    DECLARE v_has_shipping_cost INT DEFAULT 0;
    DECLARE v_transportation_cost DECIMAL(12,2);

    IF COALESCE(@skip_transportation_recalc_during_simulation, 0) = 1 THEN
        LEAVE trigger_body;
    END IF;

    SELECT COUNT(*)
    INTO v_has_shipping_cost
    FROM `shipping_cost` sc
    WHERE sc.`package_id` = OLD.`package_id`;

    IF v_has_shipping_cost > 0 THEN
        CALL `CalculateTransporation`(OLD.`package_id`, v_transportation_cost);
    END IF;
END $$

/* ------------------------------------------------------------------------- */
/* Drop procedures first so the script can be rerun safely.                  */
/* ------------------------------------------------------------------------- */

DROP PROCEDURE IF EXISTS `sim_RunMiddleMileLifecycleBatch` $$
DROP PROCEDURE IF EXISTS `sim_ApplyIncidentPlanForPhase` $$
DROP PROCEDURE IF EXISTS `sim_UpdateSnapshotFromAppliedPlan` $$
DROP PROCEDURE IF EXISTS `sim_ApplyMovementPhasePlanChunked` $$
DROP PROCEDURE IF EXISTS `sim_ValidateMovementPhasePlan` $$
DROP PROCEDURE IF EXISTS `sim_GenerateNextMovementPhasePlan` $$
DROP PROCEDURE IF EXISTS `sim_BuildNextFacilityCacheForPhase` $$
DROP PROCEDURE IF EXISTS `sim_MarkMiddleMileCompletePackages` $$
DROP PROCEDURE IF EXISTS `sim_SelectIncidentCandidatesForPhase` $$
DROP PROCEDURE IF EXISTS `sim_FreezeRecentEligiblePackages` $$
DROP PROCEDURE IF EXISTS `sim_BuildInitialLatestSnapshot` $$
DROP PROCEDURE IF EXISTS `sim_StartLifecycleBatch` $$

/* ------------------------------------------------------------------------- */
/* 1. Start a lifecycle simulation batch.                                    */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_StartLifecycleBatch`(
    IN p_incident_rate DECIMAL(10,6),
    IN p_recent_freeze_rate DECIMAL(10,6),
    IN p_max_phases INT,
    IN p_notes VARCHAR(500),
    OUT p_batch_id BIGINT
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_max_ts DATETIME;
    DECLARE v_recent_month_start DATE;
    DECLARE v_missing_route_plan_count BIGINT DEFAULT 0;
    DECLARE v_missing_origin_to_facility_count BIGINT DEFAULT 0;

    IF p_max_phases IS NULL OR p_max_phases < 1 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'p_max_phases must be at least 1.';
    END IF;

    SELECT MAX(pm.`event_timestamp`)
    INTO v_max_ts
    FROM `package_movement` pm;

    IF v_max_ts IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'package_movement is empty; simulation requires existing movement history.';
    END IF;

    SET v_recent_month_start = DATE_SUB(DATE(v_max_ts), INTERVAL 1 MONTH);

    SELECT COUNT(*)
    INTO v_missing_route_plan_count
    FROM `package` p
    LEFT JOIN `package_route_plan` prp
        ON prp.`package_id` = p.`package_id`
    WHERE prp.`package_id` IS NULL;

    IF v_missing_route_plan_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = CONCAT(
                'Simulation preflight failed: ',
                v_missing_route_plan_count,
                ' packages are missing package_route_plan rows. Run package_route_plan_backfill.sql first.'
            );
    END IF;

    SELECT COUNT(*)
    INTO v_missing_origin_to_facility_count
    FROM `package_movement` pm
    JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
    WHERE met.`event_type_name` = 'Sent To Facility'
      AND pm.`to_facility_id` IS NULL;

    IF v_missing_origin_to_facility_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = CONCAT(
                'Simulation preflight failed: ',
                v_missing_origin_to_facility_count,
                ' historical "Sent To Facility" rows still have NULL to_facility_id. Run package_movement_to_facility_origin_backfill.sql first.'
            );
    END IF;

    INSERT INTO `sim_lifecycle_batch` (
        `batch_status`,
        `max_simulated_data_timestamp`,
        `recent_month_start`,
        `incident_rate`,
        `recent_freeze_rate`,
        `max_phases`,
        `notes`
    )
    VALUES (
        'RUNNING',
        v_max_ts,
        v_recent_month_start,
        p_incident_rate,
        p_recent_freeze_rate,
        p_max_phases,
        p_notes
    );

    SET p_batch_id = LAST_INSERT_ID();
END $$

/* ------------------------------------------------------------------------- */
/* 2. Build one-row-per-package latest snapshot once at batch start.         */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_BuildInitialLatestSnapshot`(
    IN p_batch_id BIGINT
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_recent_month_start DATE;

    SELECT b.`recent_month_start`
    INTO v_recent_month_start
    FROM `sim_lifecycle_batch` b
    WHERE b.`batch_id` = p_batch_id;

    IF v_recent_month_start IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Simulation batch not found for sim_BuildInitialLatestSnapshot.';
    END IF;

    DELETE FROM `sim_package_latest_snapshot`
    WHERE `batch_id` = p_batch_id;

    INSERT INTO `sim_package_latest_snapshot` (
        `batch_id`,
        `package_id`,
        `latest_package_movement_id`,
        `latest_event_type_id`,
        `latest_event_type_name`,
        `latest_status_id`,
        `latest_status_name`,
        `latest_facility_id`,
        `latest_from_facility_id`,
        `latest_to_facility_id`,
        `latest_event_timestamp`,
        `current_facility_id`,
        `current_facility_type_id`,
        `current_facility_type_name`,
        `package_flow_type_id`,
        `package_flow_type_name`,
        `service_type_id`,
        `service_type_name`,
        `planned_origin_facility_id`,
        `planned_destination_facility_id`,
        `destination_facility_type_id`,
        `destination_facility_type_name`,
        `is_recent_month`,
        `is_final_or_excluded`,
        `exclusion_reason`
    )
    WITH latest_movement AS (
        SELECT
            pm.`package_id`,
            pm.`package_movement_id`,
            pm.`package_movement_event_type_id`,
            met.`event_type_name`,
            pm.`package_status_id`,
            ps.`status_name`,
            pm.`facility_id`,
            pm.`from_facility_id`,
            pm.`to_facility_id`,
            pm.`event_timestamp`,
            ROW_NUMBER() OVER (
                PARTITION BY pm.`package_id`
                ORDER BY pm.`event_timestamp` DESC, pm.`package_movement_id` DESC
            ) AS rn
        FROM `package_movement` pm
        JOIN `package_movement_event_type` met
            ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
        JOIN `package_status` ps
            ON ps.`package_status_id` = pm.`package_status_id`
    )
    SELECT
        p_batch_id,
        p.`package_id`,
        lm.`package_movement_id`,
        lm.`package_movement_event_type_id`,
        lm.`event_type_name`,
        lm.`package_status_id`,
        lm.`status_name`,
        lm.`facility_id`,
        lm.`from_facility_id`,
        lm.`to_facility_id`,
        lm.`event_timestamp`,
        CASE
            WHEN lm.`event_type_name` = 'Sent To Facility' THEN lm.`to_facility_id`
            ELSE lm.`facility_id`
        END AS current_facility_id,
        cft.`facility_type_id`,
        cft.`facility_type_name`,
        p.`package_flow_type_id`,
        pft.`package_flow_type_name`,
        p.`service_type_id`,
        st.`service_type_name`,
        prp.`planned_origin_facility_id`,
        prp.`planned_destination_facility_id`,
        dft.`facility_type_id`,
        dft.`facility_type_name`,
        CASE
            WHEN lm.`event_timestamp` IS NOT NULL
             AND lm.`event_timestamp` >= v_recent_month_start THEN 1
            ELSE 0
        END,
        CASE
            WHEN lm.`package_movement_id` IS NULL THEN 1
            WHEN COALESCE(pscur.`is_final_status`, 0) = 1 THEN 1
            WHEN prp.`planned_destination_facility_id` IS NULL THEN 1
            ELSE 0
        END,
        CASE
            WHEN lm.`package_movement_id` IS NULL THEN 'NO_MOVEMENT_HISTORY'
            WHEN COALESCE(pscur.`is_final_status`, 0) = 1 THEN 'FINAL_PACKAGE_STATUS'
            WHEN prp.`planned_destination_facility_id` IS NULL THEN 'MISSING_PLANNED_DESTINATION'
            ELSE NULL
        END
    FROM `package` p
    JOIN `package_flow_type` pft
        ON pft.`package_flow_type_id` = p.`package_flow_type_id`
    LEFT JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    LEFT JOIN latest_movement lm
        ON lm.`package_id` = p.`package_id`
       AND lm.`rn` = 1
    LEFT JOIN `package_status` pscur
        ON pscur.`package_status_id` = p.`package_status_id`
    LEFT JOIN `package_route_plan` prp
        ON prp.`package_id` = p.`package_id`
    LEFT JOIN `facility` cf
        ON cf.`facility_id` = CASE
            WHEN lm.`event_type_name` = 'Sent To Facility' THEN lm.`to_facility_id`
            ELSE lm.`facility_id`
        END
    LEFT JOIN `facility_type` cft
        ON cft.`facility_type_id` = cf.`facility_type_id`
    LEFT JOIN `facility` df
        ON df.`facility_id` = prp.`planned_destination_facility_id`
    LEFT JOIN `facility_type` dft
        ON dft.`facility_type_id` = df.`facility_type_id`;
END $$

/* ------------------------------------------------------------------------- */
/* 3. Freeze a deterministic sample of recent packages.                      */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_FreezeRecentEligiblePackages`(
    IN p_batch_id BIGINT,
    IN p_phase_number INT,
    IN p_recent_freeze_rate DECIMAL(10,6)
)
SQL SECURITY INVOKER
BEGIN
    INSERT IGNORE INTO `sim_package_freeze_plan` (
        `batch_id`,
        `package_id`,
        `freeze_reason`,
        `source_phase_number`,
        `freeze_note`
    )
    SELECT
        p_batch_id,
        s.`package_id`,
        'RECENT_MONTH_FROZEN',
        p_phase_number,
        CONCAT('Deterministically frozen from recent-month cohort at rate ', FORMAT(p_recent_freeze_rate, 6), '.')
    FROM `sim_package_latest_snapshot` s
    WHERE s.`batch_id` = p_batch_id
      AND s.`is_recent_month` = 1
      AND s.`is_final_or_excluded` = 0
      AND MOD(CRC32(CONCAT(HEX(s.`package_id`), ':freeze:', p_batch_id)), 1000000)
            < ROUND(COALESCE(p_recent_freeze_rate, 0) * 1000000, 0);
END $$

/* ------------------------------------------------------------------------- */
/* 4. Select incident candidates for the phase.                              */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_SelectIncidentCandidatesForPhase`(
    IN p_batch_id BIGINT,
    IN p_phase_number INT,
    IN p_incident_rate DECIMAL(10,6)
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_recent_month_start DATE;
    DECLARE v_target_count BIGINT DEFAULT 0;

    DELETE FROM `sim_incident_plan`
    WHERE `batch_id` = p_batch_id
      AND `phase_number` = p_phase_number;

    SELECT `recent_month_start`
    INTO v_recent_month_start
    FROM `sim_lifecycle_batch`
    WHERE `batch_id` = p_batch_id;

    SELECT ROUND(COUNT(*) * COALESCE(p_incident_rate, 0), 0)
    INTO v_target_count
    FROM `sim_package_latest_snapshot` s
    WHERE s.`batch_id` = p_batch_id
      AND s.`is_final_or_excluded` = 0
      AND NOT EXISTS (
          SELECT 1
          FROM `sim_package_freeze_plan` f
          WHERE f.`batch_id` = s.`batch_id`
            AND f.`package_id` = s.`package_id`
      );

    INSERT INTO `sim_incident_plan` (
        `batch_id`,
        `phase_number`,
        `package_id`,
        `source_package_movement_id`,
        `planned_incident_type_name`,
        `planned_incident_severity_name`,
        `planned_incident_status_name`,
        `planned_incident_timestamp`,
        `planned_facility_id`,
        `incident_description`,
        `resolution_note`,
        `refund_requested`,
        `planned_refund_status`,
        `plan_status`
    )
    WITH eligible AS (
        SELECT
            s.*,
            ROW_NUMBER() OVER (
                ORDER BY CRC32(CONCAT(HEX(s.`package_id`), ':incident:', p_phase_number))
            ) AS rn,
            MOD(CRC32(CONCAT(HEX(s.`package_id`), ':sev:', p_phase_number)), 1000) AS severity_roll,
            MOD(CRC32(CONCAT(HEX(s.`package_id`), ':type:', p_phase_number)), 1000) AS type_roll,
            MOD(CRC32(CONCAT(HEX(s.`package_id`), ':status:', p_phase_number)), 1000) AS status_roll,
            MOD(CRC32(CONCAT(HEX(s.`package_id`), ':refund:', p_phase_number)), 1000) AS refund_roll,
            MOD(CRC32(CONCAT(HEX(s.`package_id`), ':ts:', p_phase_number)), 1440) AS ts_offset_minutes
        FROM `sim_package_latest_snapshot` s
        WHERE s.`batch_id` = p_batch_id
          AND s.`is_final_or_excluded` = 0
          AND s.`latest_package_movement_id` IS NOT NULL
          AND NOT EXISTS (
              SELECT 1
              FROM `sim_package_freeze_plan` f
              WHERE f.`batch_id` = s.`batch_id`
                AND f.`package_id` = s.`package_id`
          )
          AND NOT EXISTS (
              SELECT 1
              FROM `sim_incident_plan` ip
              WHERE ip.`batch_id` = s.`batch_id`
                AND ip.`package_id` = s.`package_id`
          )
    )
    SELECT
        p_batch_id,
        p_phase_number,
        e.`package_id`,
        e.`latest_package_movement_id`,
        CASE
            WHEN e.`type_roll` < 350 THEN 'Delayed Delivery'
            WHEN e.`type_roll` < 550 THEN 'Tracking Error'
            WHEN e.`type_roll` < 700 THEN 'Facility Issue'
            WHEN e.`type_roll` < 820 THEN 'Damaged Package'
            WHEN e.`type_roll` < 900 THEN 'Lost Package'
            WHEN e.`type_roll` < 950 THEN 'Customer Complaint'
            WHEN e.`type_roll` < 980 THEN 'Returned Package'
            ELSE 'Other'
        END,
        CASE
            WHEN e.`severity_roll` < 550 THEN 'Low'
            WHEN e.`severity_roll` < 850 THEN 'Medium'
            WHEN e.`severity_roll` < 970 THEN 'High'
            ELSE 'Critical'
        END,
        CASE
            WHEN e.`latest_event_timestamp` < DATE_SUB(v_recent_month_start, INTERVAL 2 MONTH) THEN
                CASE WHEN e.`status_roll` < 500 THEN 'Resolved' ELSE 'Closed' END
            ELSE
                CASE
                    WHEN e.`status_roll` < 250 THEN 'Open'
                    WHEN e.`status_roll` < 500 THEN 'Investigating'
                    WHEN e.`status_roll` < 800 THEN 'Resolved'
                    ELSE 'Closed'
                END
        END,
        DATE_ADD(
            e.`latest_event_timestamp`,
            INTERVAL GREATEST(10, e.`ts_offset_minutes`) MINUTE
        ),
        COALESCE(e.`current_facility_id`, e.`latest_facility_id`, e.`planned_destination_facility_id`),
        CONCAT('Simulated incident during phase ', p_phase_number, '.'),
        CASE
            WHEN e.`latest_event_timestamp` < DATE_SUB(v_recent_month_start, INTERVAL 2 MONTH)
            THEN 'Auto-resolved for older historical demo package.'
            ELSE NULL
        END,
        CASE
            WHEN e.`severity_roll` < 550 THEN CASE WHEN e.`refund_roll` < 50 THEN 1 ELSE 0 END
            WHEN e.`severity_roll` < 850 THEN CASE WHEN e.`refund_roll` < 150 THEN 1 ELSE 0 END
            WHEN e.`severity_roll` < 970 THEN CASE WHEN e.`refund_roll` < 450 THEN 1 ELSE 0 END
            ELSE CASE WHEN e.`refund_roll` < 750 THEN 1 ELSE 0 END
        END,
        CASE
            WHEN e.`latest_event_timestamp` < DATE_SUB(v_recent_month_start, INTERVAL 2 MONTH) THEN
                CASE WHEN e.`refund_roll` < 500 THEN 'Approved' ELSE 'Rejected' END
            ELSE
                CASE
                    WHEN e.`refund_roll` < 400 THEN 'Pending'
                    WHEN e.`refund_roll` < 700 THEN 'Approved'
                    ELSE 'Rejected'
                END
        END,
        'PLANNED'
    FROM eligible e
    WHERE e.`rn` <= v_target_count;

    INSERT IGNORE INTO `sim_package_freeze_plan` (
        `batch_id`,
        `package_id`,
        `freeze_reason`,
        `source_phase_number`,
        `freeze_note`
    )
    SELECT
        p_batch_id,
        ip.`package_id`,
        'INCIDENT_SELECTED',
        p_phase_number,
        CONCAT('Incident planned for phase ', p_phase_number, '.')
    FROM `sim_incident_plan` ip
    WHERE ip.`batch_id` = p_batch_id
      AND ip.`phase_number` = p_phase_number;
END $$

/* ------------------------------------------------------------------------- */
/* 5. Freeze packages that are already done with middle-mile advancement.    */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_MarkMiddleMileCompletePackages`(
    IN p_batch_id BIGINT,
    IN p_phase_number INT
)
SQL SECURITY INVOKER
BEGIN
    INSERT IGNORE INTO `sim_package_freeze_plan` (
        `batch_id`,
        `package_id`,
        `freeze_reason`,
        `source_phase_number`,
        `freeze_note`
    )
    SELECT
        p_batch_id,
        s.`package_id`,
        'AT_PLANNED_DESTINATION',
        p_phase_number,
        'Current facility already matches the planned destination facility.'
    FROM `sim_package_latest_snapshot` s
    WHERE s.`batch_id` = p_batch_id
      AND s.`is_final_or_excluded` = 0
      AND s.`planned_destination_facility_id` IS NOT NULL
      AND s.`current_facility_id` = s.`planned_destination_facility_id`;
END $$

/* ------------------------------------------------------------------------- */
/* 6. Build next-hop facility cache for outbound phase plans.                */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_BuildNextFacilityCacheForPhase`(
    IN p_batch_id BIGINT,
    IN p_phase_number INT
)
SQL SECURITY INVOKER
BEGIN
    DELETE FROM `sim_next_facility_cache`
    WHERE `batch_id` = p_batch_id
      AND `phase_number` = p_phase_number;

    INSERT INTO `sim_next_facility_cache` (
        `batch_id`,
        `phase_number`,
        `package_id`,
        `route_context_hash`,
        `package_flow_type_name`,
        `current_facility_id`,
        `current_facility_type_name`,
        `planned_destination_facility_id`,
        `planned_destination_facility_type_name`,
        `selected_to_facility_id`,
        `selected_to_facility_type_name`,
        `route_decision`,
        `validation_status`,
        `validation_error`
    )
    WITH base AS (
        SELECT
            s.`package_id`,
            s.`package_flow_type_name`,
            s.`current_facility_id`,
            s.`current_facility_type_name`,
            s.`planned_destination_facility_id`,
            s.`destination_facility_type_name`,
            SHA2(
                CONCAT(
                    s.`package_flow_type_name`, '|',
                    COALESCE(s.`current_facility_id`, -1), '|',
                    COALESCE(s.`current_facility_type_name`, 'NULL'), '|',
                    COALESCE(s.`planned_destination_facility_id`, -1)
                ),
                256
            ) AS route_context_hash
        FROM `sim_package_latest_snapshot` s
        WHERE s.`batch_id` = p_batch_id
          AND s.`is_final_or_excluded` = 0
          AND s.`latest_package_movement_id` IS NOT NULL
          AND s.`latest_event_type_name` = 'Sorted At Facility'
          AND s.`current_facility_id` IS NOT NULL
          AND s.`planned_destination_facility_id` IS NOT NULL
          AND NOT EXISTS (
              SELECT 1
              FROM `sim_package_freeze_plan` f
              WHERE f.`batch_id` = s.`batch_id`
                AND f.`package_id` = s.`package_id`
          )
    ),
    route_context AS (
        SELECT DISTINCT
            b.`route_context_hash`,
            b.`package_flow_type_name`,
            b.`current_facility_id`,
            b.`current_facility_type_name`,
            b.`planned_destination_facility_id`,
            b.`destination_facility_type_name`
        FROM base b
    ),
    route_geo AS (
        SELECT
            rc.*,
            curf.`facility_id` AS current_facility_id_resolved,
            destf.`facility_id` AS destination_facility_id_resolved,
            curz.`latitude` AS current_latitude,
            curz.`longitude` AS current_longitude,
            destz.`latitude` AS destination_latitude,
            destz.`longitude` AS destination_longitude
        FROM route_context rc
        JOIN `facility` curf
            ON curf.`facility_id` = rc.`current_facility_id`
        JOIN `facility` destf
            ON destf.`facility_id` = rc.`planned_destination_facility_id`
        LEFT JOIN `zip_geo` curz
            ON curz.`zip_code` = LEFT(TRIM(curf.`zip_code`), 5)
        LEFT JOIN `zip_geo` destz
            ON destz.`zip_code` = LEFT(TRIM(destf.`zip_code`), 5)
    ),
    candidate_pool AS (
        SELECT
            rg.`route_context_hash`,
            c.`facility_id`,
            cft.`facility_type_name`,
            ROW_NUMBER() OVER (
                PARTITION BY rg.`route_context_hash`
                ORDER BY
                    (POW(cz.`latitude` - rg.`destination_latitude`, 2) + POW(cz.`longitude` - rg.`destination_longitude`, 2)),
                    c.`facility_id`
            ) AS rn
        FROM route_geo rg
        JOIN `facility` c
            ON c.`facility_id` NOT IN (rg.`current_facility_id`, rg.`planned_destination_facility_id`)
        JOIN `facility_type` cft
            ON cft.`facility_type_id` = c.`facility_type_id`
        LEFT JOIN `zip_geo` cz
            ON cz.`zip_code` = LEFT(TRIM(c.`zip_code`), 5)
        WHERE rg.`current_latitude` IS NOT NULL
          AND rg.`current_longitude` IS NOT NULL
          AND rg.`destination_latitude` IS NOT NULL
          AND rg.`destination_longitude` IS NOT NULL
          AND cz.`latitude` IS NOT NULL
          AND cz.`longitude` IS NOT NULL
          AND (
                (POW(cz.`latitude` - rg.`destination_latitude`, 2) + POW(cz.`longitude` - rg.`destination_longitude`, 2))
                <
                (POW(rg.`current_latitude` - rg.`destination_latitude`, 2) + POW(rg.`current_longitude` - rg.`destination_longitude`, 2))
              )
          AND (
                (rg.`package_flow_type_name` = 'P2P'
                 AND rg.`current_facility_type_name` = 'Post Office'
                 AND cft.`facility_type_name` = 'Network Facilities')
             OR (rg.`package_flow_type_name` = 'P2P'
                 AND rg.`current_facility_type_name` = 'Network Facilities'
                 AND cft.`facility_type_name` = 'Mail Processing')
             OR (rg.`package_flow_type_name` = 'P2P'
                 AND rg.`current_facility_type_name` = 'Mail Processing'
                 AND cft.`facility_type_name` = 'Network Facilities')
             OR (rg.`package_flow_type_name` = 'B2C'
                 AND rg.`current_facility_type_name` = 'Mail Processing'
                 AND cft.`facility_type_name` IN ('Network Facilities', 'Mail Processing'))
          )
    ),
    context_choice AS (
        SELECT
            rg.`route_context_hash`,
            COALESCE(cp.`facility_id`, rg.`planned_destination_facility_id`) AS selected_to_facility_id,
            COALESCE(cp.`facility_type_name`, rg.`destination_facility_type_name`) AS selected_to_facility_type_name,
            CASE
                WHEN cp.`facility_id` IS NOT NULL THEN 'INTERMEDIATE_FACILITY'
                WHEN rg.`current_facility_type_name` = 'Network Facilities'
                     AND rg.`package_flow_type_name` = 'B2C' THEN 'DESTINATION_POST_OFFICE'
                ELSE 'DIRECT_TO_PLANNED_DESTINATION'
            END AS route_decision
        FROM route_geo rg
        LEFT JOIN candidate_pool cp
            ON cp.`route_context_hash` = rg.`route_context_hash`
           AND cp.`rn` = 1
    )
    SELECT
        p_batch_id,
        p_phase_number,
        b.`package_id`,
        b.`route_context_hash`,
        b.`package_flow_type_name`,
        b.`current_facility_id`,
        b.`current_facility_type_name`,
        b.`planned_destination_facility_id`,
        b.`destination_facility_type_name`,
        cc.`selected_to_facility_id`,
        cc.`selected_to_facility_type_name`,
        cc.`route_decision`,
        CASE
            WHEN cc.`selected_to_facility_id` IS NULL THEN 'INVALID'
            WHEN cc.`selected_to_facility_id` = b.`current_facility_id` THEN 'INVALID'
            ELSE 'VALID'
        END,
        CASE
            WHEN cc.`selected_to_facility_id` IS NULL THEN 'Could not resolve next outbound facility.'
            WHEN cc.`selected_to_facility_id` = b.`current_facility_id` THEN 'Resolved next facility matches current facility.'
            ELSE NULL
        END
    FROM base b
    JOIN context_choice cc
        ON cc.`route_context_hash` = b.`route_context_hash`;
END $$

/* ------------------------------------------------------------------------- */
/* 7. Generate one phase of next-movement plans.                             */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_GenerateNextMovementPhasePlan`(
    IN p_batch_id BIGINT,
    IN p_phase_number INT
)
SQL SECURITY INVOKER
BEGIN
    DELETE FROM `sim_package_movement_plan`
    WHERE `batch_id` = p_batch_id
      AND `phase_number` = p_phase_number;

    INSERT INTO `sim_package_movement_plan` (
        `batch_id`,
        `phase_number`,
        `package_id`,
        `planned_event_type_id`,
        `planned_event_type_name`,
        `planned_status_id`,
        `planned_status_name`,
        `planned_facility_id`,
        `planned_from_facility_id`,
        `planned_to_facility_id`,
        `planned_employee_id`,
        `planned_event_timestamp`,
        `expected_event_timestamp`,
        `delay_minutes`,
        `delay_reason`,
        `movement_note`,
        `plan_status`,
        `route_context_hash`,
        `route_decision`
    )
    WITH base AS (
        SELECT
            s.*,
            p.`service_type_id` AS package_service_type_id,
            CASE
                WHEN s.`latest_event_type_name` = 'Sent To Facility' THEN 'Arrived At Facility'
                WHEN s.`latest_event_type_name` IN ('Received At Facility', 'Arrived At Facility') THEN 'Sorted At Facility'
                WHEN s.`latest_event_type_name` = 'Sorted At Facility' THEN 'Sent To Facility'
                ELSE NULL
            END AS next_event_type_name,
            MOD(CRC32(CONCAT(HEX(s.`package_id`), ':delay:', p_phase_number)), 1000) AS delay_roll
        FROM `sim_package_latest_snapshot` s
        JOIN `package` p
            ON p.`package_id` = s.`package_id`
        WHERE s.`batch_id` = p_batch_id
          AND s.`is_final_or_excluded` = 0
          AND s.`latest_package_movement_id` IS NOT NULL
          AND NOT EXISTS (
              SELECT 1
              FROM `sim_package_freeze_plan` f
              WHERE f.`batch_id` = s.`batch_id`
                AND f.`package_id` = s.`package_id`
          )
    ),
    routed AS (
        SELECT
            b.*,
            nfc.`route_context_hash`,
            nfc.`route_decision`,
            CASE
                WHEN b.`next_event_type_name` = 'Arrived At Facility' THEN b.`latest_to_facility_id`
                WHEN b.`next_event_type_name` = 'Sorted At Facility' THEN b.`current_facility_id`
                WHEN b.`next_event_type_name` = 'Sent To Facility' THEN b.`current_facility_id`
                ELSE NULL
            END AS planned_facility_id,
            CASE
                WHEN b.`next_event_type_name` = 'Arrived At Facility' THEN b.`latest_from_facility_id`
                WHEN b.`next_event_type_name` = 'Sent To Facility' THEN b.`current_facility_id`
                ELSE NULL
            END AS planned_from_facility_id,
            CASE
                WHEN b.`next_event_type_name` = 'Arrived At Facility' THEN b.`latest_to_facility_id`
                WHEN b.`next_event_type_name` = 'Sent To Facility' THEN nfc.`selected_to_facility_id`
                ELSE NULL
            END AS planned_to_facility_id
        FROM base b
        LEFT JOIN `sim_next_facility_cache` nfc
            ON nfc.`batch_id` = b.`batch_id`
           AND nfc.`phase_number` = p_phase_number
           AND nfc.`package_id` = b.`package_id`
        WHERE b.`next_event_type_name` IS NOT NULL
    ),
    event_status AS (
        SELECT
            r.*,
            met.`package_movement_event_type_id`,
            ps.`package_status_id`,
            ps.`status_name`
        FROM routed r
        JOIN `package_movement_event_type` met
            ON met.`event_type_name` = r.`next_event_type_name`
        JOIN `package_status` ps
            ON ps.`status_name` = met.`default_package_status_name`
    ),
    delay_calc AS (
        SELECT
            es.*,
            CASE
                WHEN es.`next_event_type_name` = 'Arrived At Facility' THEN 240
                WHEN es.`next_event_type_name` = 'Sorted At Facility' THEN 20
                WHEN es.`next_event_type_name` = 'Sent To Facility' THEN 30
                ELSE 15
            END AS expected_minutes_after_latest,
            CASE
                WHEN es.`next_event_type_name` = 'Arrived At Facility' THEN 60 + MOD(es.`delay_roll`, 2640)
                WHEN es.`next_event_type_name` = 'Sorted At Facility' THEN 5 + MOD(es.`delay_roll`, 720)
                WHEN es.`next_event_type_name` = 'Sent To Facility' THEN 15 + MOD(es.`delay_roll`, 1080)
                ELSE 5 + MOD(es.`delay_roll`, 120)
            END AS delay_minutes_value,
            CASE
                WHEN es.`next_event_type_name` = 'Arrived At Facility' THEN 'Middle-mile travel time'
                WHEN es.`next_event_type_name` = 'Sorted At Facility' THEN 'Facility handling time'
                WHEN es.`next_event_type_name` = 'Sent To Facility' THEN 'Departure staging delay'
                ELSE 'General simulation delay'
            END AS delay_reason_value
        FROM event_status es
    ),
    staffing_needed AS (
        SELECT
            dc.*,
            ft.`facility_type_id` AS planned_facility_type_id,
            pmsr.`required_department_type_id`,
            pmsr.`requires_employee`
        FROM delay_calc dc
        LEFT JOIN `facility` pf
            ON pf.`facility_id` = dc.`planned_facility_id`
        LEFT JOIN `facility_type` ft
            ON ft.`facility_type_id` = pf.`facility_type_id`
        LEFT JOIN `package_movement_staffing_rule` pmsr
            ON pmsr.`package_flow_type_id` = dc.`package_flow_type_id`
           AND pmsr.`package_movement_event_type_id` = dc.`package_movement_event_type_id`
           AND pmsr.`facility_type_id` = ft.`facility_type_id`
    ),
    employee_pool AS (
        SELECT
            d.`facility_id`,
            d.`department_type_id`,
            e.`employee_id`,
            ROW_NUMBER() OVER (
                PARTITION BY d.`facility_id`, d.`department_type_id`
                ORDER BY e.`employee_id`
            ) AS employee_slot,
            COUNT(*) OVER (
                PARTITION BY d.`facility_id`, d.`department_type_id`
            ) AS employee_count
        FROM `departments` d
        JOIN `employee` e
            ON e.`department_id` = d.`department_id`
    )
    SELECT
        p_batch_id,
        p_phase_number,
        sn.`package_id`,
        sn.`package_movement_event_type_id`,
        sn.`next_event_type_name`,
        sn.`package_status_id`,
        sn.`status_name`,
        sn.`planned_facility_id`,
        sn.`planned_from_facility_id`,
        sn.`planned_to_facility_id`,
        CASE
            WHEN COALESCE(sn.`requires_employee`, 0) = 1 THEN ep.`employee_id`
            ELSE NULL
        END,
        DATE_ADD(
            DATE_ADD(sn.`latest_event_timestamp`, INTERVAL sn.`expected_minutes_after_latest` MINUTE),
            INTERVAL sn.`delay_minutes_value` MINUTE
        ),
        DATE_ADD(sn.`latest_event_timestamp`, INTERVAL sn.`expected_minutes_after_latest` MINUTE),
        sn.`delay_minutes_value`,
        sn.`delay_reason_value`,
        CONCAT('Simulated phase ', p_phase_number, ': ', sn.`next_event_type_name`, '.'),
        'PLANNED',
        sn.`route_context_hash`,
        sn.`route_decision`
    FROM staffing_needed sn
    LEFT JOIN employee_pool ep
        ON ep.`facility_id` = sn.`planned_facility_id`
       AND ep.`department_type_id` = sn.`required_department_type_id`
       AND ep.`employee_slot` = CASE
            WHEN COALESCE(ep.`employee_count`, 0) = 0 THEN NULL
            ELSE 1 + MOD(
                CRC32(CONCAT(HEX(sn.`package_id`), ':emp:', p_phase_number)),
                ep.`employee_count`
            )
       END;
END $$

/* ------------------------------------------------------------------------- */
/* 8. Validate movement plan rows for the phase.                             */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_ValidateMovementPhasePlan`(
    IN p_batch_id BIGINT,
    IN p_phase_number INT
)
SQL SECURITY INVOKER
BEGIN
    UPDATE `sim_package_movement_plan`
    SET
        `plan_status` = 'PLANNED',
        `validation_error` = NULL
    WHERE `batch_id` = p_batch_id
      AND `phase_number` = p_phase_number;

    UPDATE `sim_package_movement_plan` mp
    LEFT JOIN `package` p
        ON p.`package_id` = mp.`package_id`
    SET
        mp.`plan_status` = 'INVALID',
        mp.`validation_error` = 'Package does not exist.'
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND p.`package_id` IS NULL;

    UPDATE `sim_package_movement_plan` mp
    JOIN `sim_package_latest_snapshot` s
        ON s.`batch_id` = mp.`batch_id`
       AND s.`package_id` = mp.`package_id`
    SET
        mp.`plan_status` = 'INVALID',
        mp.`validation_error` = 'Package is final or excluded in snapshot.'
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND mp.`plan_status` <> 'INVALID'
      AND s.`is_final_or_excluded` = 1;

    UPDATE `sim_package_movement_plan` mp
    SET
        mp.`plan_status` = 'INVALID',
        mp.`validation_error` = 'Package is frozen for this batch.'
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND mp.`plan_status` <> 'INVALID'
      AND EXISTS (
          SELECT 1
          FROM `sim_package_freeze_plan` f
          WHERE f.`batch_id` = mp.`batch_id`
            AND f.`package_id` = mp.`package_id`
      );

    UPDATE `sim_package_movement_plan` mp
    JOIN `sim_package_latest_snapshot` s
        ON s.`batch_id` = mp.`batch_id`
       AND s.`package_id` = mp.`package_id`
    SET
        mp.`plan_status` = 'INVALID',
        mp.`validation_error` = 'Planned timestamp must be greater than latest movement timestamp.'
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND mp.`plan_status` <> 'INVALID'
      AND mp.`planned_event_timestamp` <= s.`latest_event_timestamp`;

    UPDATE `sim_package_movement_plan` mp
    LEFT JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = mp.`planned_event_type_id`
    LEFT JOIN `package_status` ps
        ON ps.`package_status_id` = mp.`planned_status_id`
    SET
        mp.`plan_status` = 'INVALID',
        mp.`validation_error` = 'Planned event/status combination could not be resolved.'
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND mp.`plan_status` <> 'INVALID'
      AND (
            met.`package_movement_event_type_id` IS NULL
            OR ps.`package_status_id` IS NULL
            OR ps.`status_name` <> met.`default_package_status_name`
          );

    UPDATE `sim_package_movement_plan` mp
    JOIN `package` p
        ON p.`package_id` = mp.`package_id`
    JOIN `package_status` ps
        ON ps.`package_status_id` = mp.`planned_status_id`
    SET
        mp.`plan_status` = 'INVALID',
        mp.`validation_error` = 'Planned status is not allowed for the package service type.'
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND mp.`plan_status` <> 'INVALID'
      AND ps.`allowed_service_type_id` IS NOT NULL
      AND (
            p.`service_type_id` IS NULL
            OR ps.`allowed_service_type_id` <> p.`service_type_id`
          );

    UPDATE `sim_package_movement_plan` mp
    LEFT JOIN `facility` pf
        ON pf.`facility_id` = mp.`planned_facility_id`
    LEFT JOIN `facility` ff
        ON ff.`facility_id` = mp.`planned_from_facility_id`
    LEFT JOIN `facility` tf
        ON tf.`facility_id` = mp.`planned_to_facility_id`
    SET
        mp.`plan_status` = 'INVALID',
        mp.`validation_error` = CASE
            WHEN pf.`facility_id` IS NULL THEN 'Planned facility does not exist.'
            WHEN mp.`planned_from_facility_id` IS NOT NULL AND ff.`facility_id` IS NULL THEN 'Planned from facility does not exist.'
            WHEN mp.`planned_to_facility_id` IS NOT NULL AND tf.`facility_id` IS NULL THEN 'Planned to facility does not exist.'
            ELSE mp.`validation_error`
        END
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND mp.`plan_status` <> 'INVALID'
      AND (
            pf.`facility_id` IS NULL
            OR (mp.`planned_from_facility_id` IS NOT NULL AND ff.`facility_id` IS NULL)
            OR (mp.`planned_to_facility_id` IS NOT NULL AND tf.`facility_id` IS NULL)
          );

    UPDATE `sim_package_movement_plan` mp
    JOIN `package` p
        ON p.`package_id` = mp.`package_id`
    LEFT JOIN `package_flow_event_rule` pfer
        ON pfer.`package_flow_type_id` = p.`package_flow_type_id`
       AND pfer.`package_movement_event_type_id` = mp.`planned_event_type_id`
    SET
        mp.`plan_status` = 'INVALID',
        mp.`validation_error` = 'Event type is not allowed for this package flow type.'
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND mp.`plan_status` <> 'INVALID'
      AND (
            pfer.`package_flow_type_id` IS NULL
            OR COALESCE(pfer.`is_allowed`, 0) = 0
          );

    UPDATE `sim_package_movement_plan` mp
    LEFT JOIN `package_movement_field_rule` pmfr
        ON pmfr.`package_movement_event_type_id` = mp.`planned_event_type_id`
    SET
        mp.`plan_status` = 'INVALID',
        mp.`validation_error` = CASE
            WHEN pmfr.`package_movement_event_type_id` IS NULL THEN 'Field rule is missing for the planned event.'
            WHEN pmfr.`requires_facility_id` = 1 AND mp.`planned_facility_id` IS NULL THEN 'Field rule requires facility_id.'
            WHEN pmfr.`requires_from_facility_id` = 1 AND mp.`planned_from_facility_id` IS NULL THEN 'Field rule requires from_facility_id.'
            WHEN pmfr.`requires_to_facility_id` = 1 AND mp.`planned_to_facility_id` IS NULL THEN 'Field rule requires to_facility_id.'
            WHEN COALESCE(pmfr.`allows_from_facility_id`, 1) = 0 AND mp.`planned_from_facility_id` IS NOT NULL THEN 'Field rule does not allow from_facility_id.'
            WHEN COALESCE(pmfr.`allows_to_facility_id`, 1) = 0 AND mp.`planned_to_facility_id` IS NOT NULL THEN 'Field rule does not allow to_facility_id.'
            WHEN COALESCE(pmfr.`facility_id_must_equal_from_facility_id`, 0) = 1
                 AND NOT (mp.`planned_facility_id` <=> mp.`planned_from_facility_id`) THEN 'Field rule requires facility_id = from_facility_id.'
            WHEN COALESCE(pmfr.`facility_id_must_equal_to_facility_id`, 0) = 1
                 AND NOT (mp.`planned_facility_id` <=> mp.`planned_to_facility_id`) THEN 'Field rule requires facility_id = to_facility_id.'
            ELSE mp.`validation_error`
        END
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND mp.`plan_status` <> 'INVALID'
      AND (
            pmfr.`package_movement_event_type_id` IS NULL
            OR (pmfr.`requires_facility_id` = 1 AND mp.`planned_facility_id` IS NULL)
            OR (pmfr.`requires_from_facility_id` = 1 AND mp.`planned_from_facility_id` IS NULL)
            OR (pmfr.`requires_to_facility_id` = 1 AND mp.`planned_to_facility_id` IS NULL)
            OR (COALESCE(pmfr.`allows_from_facility_id`, 1) = 0 AND mp.`planned_from_facility_id` IS NOT NULL)
            OR (COALESCE(pmfr.`allows_to_facility_id`, 1) = 0 AND mp.`planned_to_facility_id` IS NOT NULL)
            OR (COALESCE(pmfr.`facility_id_must_equal_from_facility_id`, 0) = 1
                AND NOT (mp.`planned_facility_id` <=> mp.`planned_from_facility_id`))
            OR (COALESCE(pmfr.`facility_id_must_equal_to_facility_id`, 0) = 1
                AND NOT (mp.`planned_facility_id` <=> mp.`planned_to_facility_id`))
          );

    UPDATE `sim_package_movement_plan` mp
    JOIN `package` p
        ON p.`package_id` = mp.`package_id`
    JOIN `facility` pf
        ON pf.`facility_id` = mp.`planned_facility_id`
    LEFT JOIN `package_movement_staffing_rule` pmsr
        ON pmsr.`package_flow_type_id` = p.`package_flow_type_id`
       AND pmsr.`package_movement_event_type_id` = mp.`planned_event_type_id`
       AND pmsr.`facility_type_id` = pf.`facility_type_id`
    LEFT JOIN `employee` e
        ON e.`employee_id` = mp.`planned_employee_id`
    LEFT JOIN `departments` d
        ON d.`department_id` = e.`department_id`
    SET
        mp.`plan_status` = 'INVALID',
        mp.`validation_error` = CASE
            WHEN pmsr.`package_flow_type_id` IS NULL THEN 'Staffing rule is missing for the planned event and facility type.'
            WHEN pmsr.`requires_employee` = 1 AND mp.`planned_employee_id` IS NULL THEN 'Required employee could not be resolved.'
            WHEN pmsr.`requires_employee` = 1 AND e.`employee_id` IS NULL THEN 'Planned employee does not exist.'
            WHEN pmsr.`requires_employee` = 1 AND d.`facility_id` <> mp.`planned_facility_id` THEN 'Employee does not belong to the planned facility.'
            WHEN pmsr.`requires_employee` = 1 AND d.`department_type_id` <> pmsr.`required_department_type_id` THEN 'Employee department does not match staffing rule.'
            ELSE mp.`validation_error`
        END
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND mp.`plan_status` <> 'INVALID'
      AND (
            pmsr.`package_flow_type_id` IS NULL
            OR (pmsr.`requires_employee` = 1 AND mp.`planned_employee_id` IS NULL)
            OR (pmsr.`requires_employee` = 1 AND e.`employee_id` IS NULL)
            OR (pmsr.`requires_employee` = 1 AND d.`facility_id` <> mp.`planned_facility_id`)
            OR (pmsr.`requires_employee` = 1 AND d.`department_type_id` <> pmsr.`required_department_type_id`)
          );

    UPDATE `sim_package_movement_plan` mp
    LEFT JOIN `sim_next_facility_cache` nfc
        ON nfc.`batch_id` = mp.`batch_id`
       AND nfc.`phase_number` = mp.`phase_number`
       AND nfc.`package_id` = mp.`package_id`
    SET
        mp.`plan_status` = 'INVALID',
        mp.`validation_error` = COALESCE(nfc.`validation_error`, 'Resolved route context is invalid.')
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND mp.`plan_status` <> 'INVALID'
      AND mp.`planned_event_type_name` = 'Sent To Facility'
      AND COALESCE(nfc.`validation_status`, 'INVALID') <> 'VALID';

    UPDATE `sim_package_movement_plan`
    SET `plan_status` = 'VALID'
    WHERE `batch_id` = p_batch_id
      AND `phase_number` = p_phase_number
      AND `plan_status` <> 'INVALID';

    INSERT IGNORE INTO `sim_package_freeze_plan` (
        `batch_id`,
        `package_id`,
        `freeze_reason`,
        `source_phase_number`,
        `freeze_note`
    )
    SELECT
        p_batch_id,
        mp.`package_id`,
        'VALIDATION_FAILED',
        p_phase_number,
        mp.`validation_error`
    FROM `sim_package_movement_plan` mp
    WHERE mp.`batch_id` = p_batch_id
      AND mp.`phase_number` = p_phase_number
      AND mp.`plan_status` = 'INVALID';
END $$

/* ------------------------------------------------------------------------- */
/* 9. Apply valid movement rows into package_movement in chunks.             */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_ApplyMovementPhasePlanChunked`(
    IN p_batch_id BIGINT,
    IN p_phase_number INT
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_chunk_size INT DEFAULT 5000;
    DECLARE v_rows_remaining BIGINT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SET @allow_simulation_movement_apply = NULL;
        SET @skip_transportation_recalc_during_simulation = NULL;
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'sim_ApplyMovementPhasePlanChunked failed while inserting package_movement rows.';
    END;

    DROP TEMPORARY TABLE IF EXISTS `tmp_sim_apply_chunk`;
    CREATE TEMPORARY TABLE `tmp_sim_apply_chunk` (
        `movement_plan_id` BIGINT NOT NULL PRIMARY KEY
    ) ENGINE=Memory;

    SELECT COUNT(*)
    INTO v_rows_remaining
    FROM `sim_package_movement_plan`
    WHERE `batch_id` = p_batch_id
      AND `phase_number` = p_phase_number
      AND `plan_status` = 'VALID';

    WHILE v_rows_remaining > 0 DO
        TRUNCATE TABLE `tmp_sim_apply_chunk`;

        INSERT INTO `tmp_sim_apply_chunk` (`movement_plan_id`)
        SELECT mp.`movement_plan_id`
        FROM `sim_package_movement_plan` mp
        WHERE mp.`batch_id` = p_batch_id
          AND mp.`phase_number` = p_phase_number
          AND mp.`plan_status` = 'VALID'
        ORDER BY mp.`planned_event_timestamp`, mp.`movement_plan_id`
        LIMIT v_chunk_size;

        UPDATE `sim_package_movement_plan` mp
        JOIN `tmp_sim_apply_chunk` tc
            ON tc.`movement_plan_id` = mp.`movement_plan_id`
        SET
            mp.`plan_status` = 'APPLYING',
            mp.`chunk_sequence` = mp.`movement_plan_id`
        WHERE mp.`batch_id` = p_batch_id
          AND mp.`phase_number` = p_phase_number;

        START TRANSACTION;
        SET @allow_simulation_movement_apply = 1;
        SET @skip_transportation_recalc_during_simulation = 1;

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
            mp.`package_id`,
            mp.`planned_event_type_id`,
            mp.`planned_status_id`,
            mp.`planned_facility_id`,
            mp.`planned_from_facility_id`,
            mp.`planned_to_facility_id`,
            mp.`planned_employee_id`,
            mp.`planned_event_timestamp`,
            mp.`movement_note`
        FROM `sim_package_movement_plan` mp
        JOIN `tmp_sim_apply_chunk` tc
            ON tc.`movement_plan_id` = mp.`movement_plan_id`
        ORDER BY mp.`planned_event_timestamp`, mp.`movement_plan_id`;

        UPDATE `sim_package_movement_plan` mp
        JOIN `tmp_sim_apply_chunk` tc
            ON tc.`movement_plan_id` = mp.`movement_plan_id`
        JOIN `package_movement` pm
            ON pm.`package_id` = mp.`package_id`
           AND pm.`package_movement_event_type_id` = mp.`planned_event_type_id`
           AND pm.`package_status_id` = mp.`planned_status_id`
           AND pm.`event_timestamp` = mp.`planned_event_timestamp`
           AND (pm.`facility_id` <=> mp.`planned_facility_id`)
           AND (pm.`from_facility_id` <=> mp.`planned_from_facility_id`)
           AND (pm.`to_facility_id` <=> mp.`planned_to_facility_id`)
        SET
            mp.`applied_package_movement_id` = pm.`package_movement_id`,
            mp.`plan_status` = 'APPLIED'
        WHERE mp.`batch_id` = p_batch_id
          AND mp.`phase_number` = p_phase_number;

        SET @allow_simulation_movement_apply = NULL;
        SET @skip_transportation_recalc_during_simulation = NULL;
        COMMIT;

        SELECT COUNT(*)
        INTO v_rows_remaining
        FROM `sim_package_movement_plan`
        WHERE `batch_id` = p_batch_id
          AND `phase_number` = p_phase_number
          AND `plan_status` = 'VALID';
    END WHILE;

    DROP TEMPORARY TABLE IF EXISTS `tmp_sim_apply_chunk`;
END $$

/* ------------------------------------------------------------------------- */
/* 10. Update only touched snapshot rows after a phase apply.                */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_UpdateSnapshotFromAppliedPlan`(
    IN p_batch_id BIGINT,
    IN p_phase_number INT
)
SQL SECURITY INVOKER
BEGIN
    UPDATE `sim_package_latest_snapshot` s
    JOIN `sim_package_movement_plan` mp
        ON mp.`batch_id` = s.`batch_id`
       AND mp.`package_id` = s.`package_id`
       AND mp.`phase_number` = p_phase_number
       AND mp.`plan_status` = 'APPLIED'
    LEFT JOIN `facility` pf
        ON pf.`facility_id` = CASE
            WHEN mp.`planned_event_type_name` = 'Sent To Facility' THEN mp.`planned_to_facility_id`
            ELSE mp.`planned_facility_id`
        END
    LEFT JOIN `facility_type` pft
        ON pft.`facility_type_id` = pf.`facility_type_id`
    SET
        s.`latest_package_movement_id` = mp.`applied_package_movement_id`,
        s.`latest_event_type_id` = mp.`planned_event_type_id`,
        s.`latest_event_type_name` = mp.`planned_event_type_name`,
        s.`latest_status_id` = mp.`planned_status_id`,
        s.`latest_status_name` = mp.`planned_status_name`,
        s.`latest_facility_id` = mp.`planned_facility_id`,
        s.`latest_from_facility_id` = mp.`planned_from_facility_id`,
        s.`latest_to_facility_id` = mp.`planned_to_facility_id`,
        s.`latest_event_timestamp` = mp.`planned_event_timestamp`,
        s.`current_facility_id` = CASE
            WHEN mp.`planned_event_type_name` = 'Sent To Facility' THEN mp.`planned_to_facility_id`
            ELSE mp.`planned_facility_id`
        END,
        s.`current_facility_type_id` = pft.`facility_type_id`,
        s.`current_facility_type_name` = pft.`facility_type_name`,
        s.`is_recent_month` = CASE
            WHEN mp.`planned_event_timestamp` >= (
                SELECT b.`recent_month_start`
                FROM `sim_lifecycle_batch` b
                WHERE b.`batch_id` = p_batch_id
            ) THEN 1
            ELSE 0
        END,
        s.`is_final_or_excluded` = CASE
            WHEN COALESCE((
                SELECT ps.`is_final_status`
                FROM `package_status` ps
                WHERE ps.`package_status_id` = mp.`planned_status_id`
            ), 0) = 1 THEN 1
            WHEN s.`planned_destination_facility_id` IS NULL THEN 1
            ELSE 0
        END,
        s.`exclusion_reason` = CASE
            WHEN COALESCE((
                SELECT ps.`is_final_status`
                FROM `package_status` ps
                WHERE ps.`package_status_id` = mp.`planned_status_id`
            ), 0) = 1 THEN 'FINAL_PACKAGE_STATUS'
            WHEN s.`planned_destination_facility_id` IS NULL THEN 'MISSING_PLANNED_DESTINATION'
            ELSE NULL
        END
    WHERE s.`batch_id` = p_batch_id;
END $$

/* ------------------------------------------------------------------------- */
/* 11. Apply planned incidents and refunds for the phase.                    */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_ApplyIncidentPlanForPhase`(
    IN p_batch_id BIGINT,
    IN p_phase_number INT
)
SQL SECURITY INVOKER
BEGIN
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'sim_ApplyIncidentPlanForPhase failed while inserting incidents/refunds.';
    END;

    UPDATE `sim_incident_plan` ip
    SET
        ip.`plan_status` = 'INVALID',
        ip.`validation_error` = 'Planned facility could not be resolved.'
    WHERE ip.`batch_id` = p_batch_id
      AND ip.`phase_number` = p_phase_number
      AND ip.`plan_status` = 'PLANNED'
      AND ip.`planned_facility_id` IS NULL;

    UPDATE `sim_incident_plan` ip
    SET
        ip.`plan_status` = 'INVALID',
        ip.`validation_error` = 'Package already has a refund row; simulation will not create a second refund.'
    WHERE ip.`batch_id` = p_batch_id
      AND ip.`phase_number` = p_phase_number
      AND ip.`plan_status` = 'PLANNED'
      AND ip.`refund_requested` = 1
      AND EXISTS (
          SELECT 1
          FROM `refunds` r
          WHERE r.`package_id` = ip.`package_id`
      );

    UPDATE `sim_incident_plan` ip
    JOIN `package` p
        ON p.`package_id` = ip.`package_id`
    JOIN `sim_package_latest_snapshot` s
        ON s.`batch_id` = ip.`batch_id`
       AND s.`package_id` = ip.`package_id`
    LEFT JOIN `facility` pf
        ON pf.`facility_id` = ip.`planned_facility_id`
    LEFT JOIN `facility_type` pft
        ON pft.`facility_type_id` = pf.`facility_type_id`
    LEFT JOIN `incident_type` it
        ON it.`type_name` = ip.`planned_incident_type_name`
    LEFT JOIN `incident_status` ist
        ON ist.`status_name` = ip.`planned_incident_status_name`
    LEFT JOIN `incident_severity` isev
        ON isev.`severity_name` = ip.`planned_incident_severity_name`
    LEFT JOIN `package_movement_staffing_rule` pmsr
        ON pmsr.`package_flow_type_id` = p.`package_flow_type_id`
       AND pmsr.`package_movement_event_type_id` = s.`latest_event_type_id`
       AND pmsr.`facility_type_id` = pft.`facility_type_id`
    LEFT JOIN (
        SELECT
            d.`facility_id`,
            d.`department_type_id`,
            MIN(e.`employee_id`) AS employee_id
        FROM `departments` d
        JOIN `employee` e
            ON e.`department_id` = d.`department_id`
        GROUP BY d.`facility_id`, d.`department_type_id`
    ) ep
        ON ep.`facility_id` = ip.`planned_facility_id`
       AND ep.`department_type_id` = COALESCE(pmsr.`required_department_type_id`, 3)
    SET
        ip.`reported_by_employee_id` = ep.`employee_id`,
        ip.`resolved_by_employee_id` = CASE
            WHEN ip.`planned_incident_status_name` IN ('Resolved', 'Closed') THEN ep.`employee_id`
            ELSE NULL
        END,
        ip.`plan_status` = CASE
            WHEN it.`incident_type_id` IS NULL THEN 'INVALID'
            WHEN ist.`incident_status_id` IS NULL THEN 'INVALID'
            WHEN isev.`incident_severity_id` IS NULL THEN 'INVALID'
            WHEN ep.`employee_id` IS NULL THEN 'INVALID'
            WHEN ip.`refund_requested` = 1
                 AND NOT EXISTS (
                     SELECT 1
                     FROM `shipping_cost` sc
                     WHERE sc.`package_id` = ip.`package_id`
                 ) THEN 'INVALID'
            ELSE ip.`plan_status`
        END,
        ip.`validation_error` = CASE
            WHEN it.`incident_type_id` IS NULL THEN 'Incident type could not be resolved.'
            WHEN ist.`incident_status_id` IS NULL THEN 'Incident status could not be resolved.'
            WHEN isev.`incident_severity_id` IS NULL THEN 'Incident severity could not be resolved.'
            WHEN ep.`employee_id` IS NULL THEN 'Incident employee could not be resolved for the facility.'
            WHEN ip.`refund_requested` = 1
                 AND NOT EXISTS (
                     SELECT 1
                     FROM `shipping_cost` sc
                     WHERE sc.`package_id` = ip.`package_id`
                 ) THEN 'Refund requested but shipping_cost row is missing.'
            ELSE ip.`validation_error`
        END
    WHERE ip.`batch_id` = p_batch_id
      AND ip.`phase_number` = p_phase_number
      AND ip.`plan_status` = 'PLANNED';

    START TRANSACTION;

    INSERT INTO `incident` (
        `reported_by_employee_id`,
        `package_id`,
        `incident_type_id`,
        `incident_severity_id`,
        `incident_status_id`,
        `description`,
        `incident_date`,
        `resolved_at`,
        `resolved_by_employee_id`,
        `resolution_note`,
        `facility_id`,
        `package_movement_id`,
        `customer_id`
    )
    SELECT
        ip.`reported_by_employee_id`,
        ip.`package_id`,
        it.`incident_type_id`,
        isev.`incident_severity_id`,
        ist.`incident_status_id`,
        COALESCE(ip.`incident_description`, CONCAT('Simulated ', ip.`planned_incident_type_name`, '.')),
        ip.`planned_incident_timestamp`,
        CASE
            WHEN ip.`planned_incident_status_name` IN ('Resolved', 'Closed') THEN ip.`planned_incident_timestamp`
            ELSE NULL
        END,
        ip.`resolved_by_employee_id`,
        ip.`resolution_note`,
        ip.`planned_facility_id`,
        ip.`source_package_movement_id`,
        p.`recipient_customer_id`
    FROM `sim_incident_plan` ip
    JOIN `incident_type` it
        ON it.`type_name` = ip.`planned_incident_type_name`
    JOIN `incident_severity` isev
        ON isev.`severity_name` = ip.`planned_incident_severity_name`
    JOIN `incident_status` ist
        ON ist.`status_name` = ip.`planned_incident_status_name`
    JOIN `package` p
        ON p.`package_id` = ip.`package_id`
    WHERE ip.`batch_id` = p_batch_id
      AND ip.`phase_number` = p_phase_number
      AND ip.`plan_status` = 'PLANNED'
    ORDER BY ip.`incident_plan_id`;

    UPDATE `sim_incident_plan` ip
    JOIN `incident` i
        ON i.`package_id` = ip.`package_id`
       AND i.`incident_date` = ip.`planned_incident_timestamp`
       AND i.`package_movement_id` <=> ip.`source_package_movement_id`
       AND i.`facility_id` <=> ip.`planned_facility_id`
    SET
        ip.`applied_incident_id` = i.`incident_id`
    WHERE ip.`batch_id` = p_batch_id
      AND ip.`phase_number` = p_phase_number
      AND ip.`plan_status` = 'PLANNED';

    INSERT INTO `refunds` (
        `package_id`,
        `incident_id`,
        `refund_amount`,
        `refund_reason`,
        `refund_date`,
        `refund_status`,
        `refund_note`,
        `customer_id`,
        `reviewed_at`,
        `reviewed_by_employee_id`
    )
    SELECT
        ip.`package_id`,
        ip.`applied_incident_id`,
        ROUND(
            LEAST(
                sc.`actual_shipping_charge`,
                sc.`actual_shipping_charge` *
                CASE ip.`planned_incident_severity_name`
                    WHEN 'Low' THEN 0.15
                    WHEN 'Medium' THEN 0.35
                    WHEN 'High' THEN 0.70
                    ELSE 1.00
                END
            ),
            2
        ),
        CASE ip.`planned_incident_type_name`
            WHEN 'Delayed Delivery' THEN 'Late Delivery'
            WHEN 'Damaged Package' THEN 'Damaged Package'
            WHEN 'Lost Package' THEN 'Lost Package'
            WHEN 'Returned Package' THEN 'Returned Package'
            WHEN 'Facility Issue' THEN 'Service Failure'
            WHEN 'Tracking Error' THEN 'Service Failure'
            WHEN 'Customer Complaint' THEN 'Goodwill Adjustment'
            ELSE 'Other'
        END,
        ip.`planned_incident_timestamp`,
        ip.`planned_refund_status`,
        CONCAT('Simulated refund from phase ', p_phase_number, '.'),
        p.`recipient_customer_id`,
        CASE
            WHEN ip.`planned_refund_status` IN ('Approved', 'Rejected') THEN ip.`planned_incident_timestamp`
            ELSE NULL
        END,
        CASE
            WHEN ip.`planned_refund_status` IN ('Approved', 'Rejected') THEN ip.`reported_by_employee_id`
            ELSE NULL
        END
    FROM `sim_incident_plan` ip
    JOIN `package` p
        ON p.`package_id` = ip.`package_id`
    JOIN `shipping_cost` sc
        ON sc.`package_id` = ip.`package_id`
    WHERE ip.`batch_id` = p_batch_id
      AND ip.`phase_number` = p_phase_number
      AND ip.`plan_status` = 'PLANNED'
      AND ip.`refund_requested` = 1
      AND ip.`applied_incident_id` IS NOT NULL
    ORDER BY ip.`incident_plan_id`;

    UPDATE `sim_incident_plan` ip
    LEFT JOIN `refunds` r
        ON r.`incident_id` = ip.`applied_incident_id`
       AND r.`package_id` = ip.`package_id`
    SET
        ip.`applied_refund_id` = r.`refund_id`,
        ip.`plan_status` = CASE
            WHEN ip.`applied_incident_id` IS NOT NULL THEN 'APPLIED'
            ELSE 'INVALID'
        END,
        ip.`validation_error` = CASE
            WHEN ip.`applied_incident_id` IS NULL THEN 'Incident insert did not produce a resolvable incident_id.'
            ELSE ip.`validation_error`
        END
    WHERE ip.`batch_id` = p_batch_id
      AND ip.`phase_number` = p_phase_number
      AND ip.`plan_status` = 'PLANNED';

    COMMIT;
END $$

/* ------------------------------------------------------------------------- */
/* 12. Batch runner.                                                         */
/* ------------------------------------------------------------------------- */

CREATE PROCEDURE `sim_RunMiddleMileLifecycleBatch`(
    IN p_max_phases INT,
    IN p_incident_rate DECIMAL(10,6),
    IN p_recent_freeze_rate DECIMAL(10,6),
    IN p_notes VARCHAR(500)
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_batch_id BIGINT DEFAULT NULL;
    DECLARE v_phase INT DEFAULT 1;
    DECLARE v_valid_rows INT DEFAULT 0;
    DECLARE v_applied_rows INT DEFAULT 0;
    DECLARE v_warning_message VARCHAR(500) DEFAULT NULL;
    DECLARE v_error_message TEXT DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;

        SET @allow_simulation_movement_apply = NULL;
        SET @skip_transportation_recalc_during_simulation = NULL;

        IF v_batch_id IS NOT NULL THEN
            UPDATE `sim_lifecycle_batch`
            SET
                `ended_at` = CURRENT_TIMESTAMP,
                `batch_status` = 'FAILED',
                `failed_phase_number` = v_phase,
                `error_message` = LEFT(COALESCE(v_error_message, 'Unknown simulation error.'), 1000)
            WHERE `batch_id` = v_batch_id;
        END IF;

        RESIGNAL;
    END;

    IF p_incident_rate IS NULL OR p_incident_rate < 0.0001 OR p_incident_rate > 0.0003 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'p_incident_rate must be between 0.0001 and 0.0003.';
    END IF;

    CALL `sim_StartLifecycleBatch`(
        p_incident_rate,
        p_recent_freeze_rate,
        p_max_phases,
        p_notes,
        v_batch_id
    );

    CALL `sim_BuildInitialLatestSnapshot`(v_batch_id);
    CALL `sim_FreezeRecentEligiblePackages`(v_batch_id, 1, p_recent_freeze_rate);

    phase_loop: WHILE v_phase <= p_max_phases DO
        CALL `sim_MarkMiddleMileCompletePackages`(v_batch_id, v_phase);
        CALL `sim_SelectIncidentCandidatesForPhase`(v_batch_id, v_phase, p_incident_rate);
        CALL `sim_BuildNextFacilityCacheForPhase`(v_batch_id, v_phase);
        CALL `sim_GenerateNextMovementPhasePlan`(v_batch_id, v_phase);
        CALL `sim_ValidateMovementPhasePlan`(v_batch_id, v_phase);

        SELECT COUNT(*)
        INTO v_valid_rows
        FROM `sim_package_movement_plan`
        WHERE `batch_id` = v_batch_id
          AND `phase_number` = v_phase
          AND `plan_status` = 'VALID';

        IF v_valid_rows = 0 THEN
            SET v_warning_message = CONCAT('Stopped at phase ', v_phase, ' because there were no valid planned movement rows.');
            LEAVE phase_loop;
        END IF;

        CALL `sim_ApplyMovementPhasePlanChunked`(v_batch_id, v_phase);
        CALL `sim_UpdateSnapshotFromAppliedPlan`(v_batch_id, v_phase);
        CALL `sim_ApplyIncidentPlanForPhase`(v_batch_id, v_phase);

        SELECT COUNT(*)
        INTO v_applied_rows
        FROM `sim_package_movement_plan`
        WHERE `batch_id` = v_batch_id
          AND `phase_number` = v_phase
          AND `plan_status` = 'APPLIED';

        IF v_applied_rows = 0 THEN
            SET v_warning_message = CONCAT('Stopped at phase ', v_phase, ' because no valid movement rows were applied.');
            LEAVE phase_loop;
        END IF;

        SET v_phase = v_phase + 1;
    END WHILE;

    UPDATE `sim_lifecycle_batch`
    SET
        `ended_at` = CURRENT_TIMESTAMP,
        `batch_status` = CASE
            WHEN v_warning_message IS NULL THEN 'COMPLETED'
            ELSE 'COMPLETED_WITH_WARNINGS'
        END,
        `warning_message` = v_warning_message,
        `failed_phase_number` = NULL,
        `error_message` = NULL
    WHERE `batch_id` = v_batch_id;

    SELECT v_batch_id AS simulation_batch_id;
END $$

DELIMITER ;

/* ------------------------------------------------------------------------- */
/* Validation and reporting queries.                                         */
/* ------------------------------------------------------------------------- */

SET @sim_batch_id := (
    SELECT MAX(`batch_id`)
    FROM `sim_lifecycle_batch`
);

/* Count packages by latest movement event/status after simulation. */
WITH latest_movement AS (
    SELECT
        pm.`package_id`,
        met.`event_type_name`,
        ps.`status_name`,
        ROW_NUMBER() OVER (
            PARTITION BY pm.`package_id`
            ORDER BY pm.`event_timestamp` DESC, pm.`package_movement_id` DESC
        ) AS rn
    FROM `package_movement` pm
    JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
    JOIN `package_status` ps
        ON ps.`package_status_id` = pm.`package_status_id`
)
SELECT
    lm.`event_type_name`,
    lm.`status_name`,
    COUNT(*) AS package_count
FROM latest_movement lm
WHERE lm.`rn` = 1
GROUP BY lm.`event_type_name`, lm.`status_name`
ORDER BY package_count DESC, lm.`event_type_name`, lm.`status_name`;

/* Count applied movement rows by phase. */
SELECT
    mp.`batch_id`,
    mp.`phase_number`,
    COUNT(*) AS applied_rows
FROM `sim_package_movement_plan` mp
WHERE mp.`batch_id` = @sim_batch_id
  AND mp.`plan_status` = 'APPLIED'
GROUP BY mp.`batch_id`, mp.`phase_number`
ORDER BY mp.`phase_number`;

/* Count frozen packages by reason. */
SELECT
    f.`freeze_reason`,
    COUNT(*) AS frozen_packages
FROM `sim_package_freeze_plan` f
WHERE f.`batch_id` = @sim_batch_id
GROUP BY f.`freeze_reason`
ORDER BY frozen_packages DESC, f.`freeze_reason`;

/* Count planned incidents by phase, status, and severity. */
SELECT
    ip.`phase_number`,
    ip.`planned_incident_status_name`,
    ip.`planned_incident_severity_name`,
    COUNT(*) AS incident_count
FROM `sim_incident_plan` ip
WHERE ip.`batch_id` = @sim_batch_id
GROUP BY
    ip.`phase_number`,
    ip.`planned_incident_status_name`,
    ip.`planned_incident_severity_name`
ORDER BY
    ip.`phase_number`,
    ip.`planned_incident_status_name`,
    ip.`planned_incident_severity_name`;

/* Count invalid movement-plan rows grouped by validation error. */
SELECT
    mp.`validation_error`,
    COUNT(*) AS invalid_rows
FROM `sim_package_movement_plan` mp
WHERE mp.`batch_id` = @sim_batch_id
  AND mp.`plan_status` = 'INVALID'
GROUP BY mp.`validation_error`
ORDER BY invalid_rows DESC, mp.`validation_error`;

/* Inspect route-cache outcomes. */
SELECT
    nfc.`phase_number`,
    nfc.`validation_status`,
    nfc.`route_decision`,
    COUNT(*) AS cache_rows
FROM `sim_next_facility_cache` nfc
WHERE nfc.`batch_id` = @sim_batch_id
GROUP BY
    nfc.`phase_number`,
    nfc.`validation_status`,
    nfc.`route_decision`
ORDER BY
    nfc.`phase_number`,
    nfc.`validation_status`,
    cache_rows DESC;

/* Show failed-batch diagnostics if present. */
SELECT
    b.`batch_id`,
    b.`batch_status`,
    b.`failed_phase_number`,
    b.`warning_message`,
    b.`error_message`,
    b.`started_at`,
    b.`ended_at`
FROM `sim_lifecycle_batch` b
WHERE b.`batch_id` = @sim_batch_id;
