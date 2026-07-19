/*
  Controlled set-based backfill for package_movement.processed_by_employee_id
  in postal_bi_system.

  Design goals:
    - no cursors
    - no WHILE loops over package movements
    - no per-row procedure calls
    - no ORDER BY RAND()
    - no repeated single-row updates
    - rule-table-driven staffing validation
    - deterministic round-robin employee assignment
    - one final indexed UPDATE ... JOIN

  Notes:
    - default mode is FILL_NULL_ONLY
    - persistent staging tables are dropped/recreated on each run
    - this script intentionally does not disable foreign key checks
    - this script intentionally does not recreate package_movement triggers
      unless you choose to do so manually after verification
*/

USE `postal_bi_system`;

SET @employee_backfill_mode = COALESCE(@employee_backfill_mode, 'FILL_NULL_ONLY');
SET @allow_package_movement_employee_backfill = NULL;

DELIMITER $$

DROP PROCEDURE IF EXISTS `pkg_backfill_package_movement_employees` $$

CREATE PROCEDURE `pkg_backfill_package_movement_employees`()
SQL SECURITY INVOKER
main: BEGIN
    DECLARE v_total_package_movements BIGINT DEFAULT 0;
    DECLARE v_null_employee_rows BIGINT DEFAULT 0;
    DECLARE v_nonnull_employee_rows BIGINT DEFAULT 0;
    DECLARE v_invalid_mode_count INT DEFAULT 0;
    DECLARE v_trigger_count INT DEFAULT 0;
    DECLARE v_rule_gap_count BIGINT DEFAULT 0;
    DECLARE v_rule_missing_department_count BIGINT DEFAULT 0;
    DECLARE v_processing_facility_mismatch_count BIGINT DEFAULT 0;
    DECLARE v_missing_processing_facility_count BIGINT DEFAULT 0;
    DECLARE v_missing_required_rule_stage_count BIGINT DEFAULT 0;
    DECLARE v_missing_required_department_stage_count BIGINT DEFAULT 0;
    DECLARE v_missing_eligible_employee_count BIGINT DEFAULT 0;
    DECLARE v_invalid_assignment_count BIGINT DEFAULT 0;
    DECLARE v_target_count BIGINT DEFAULT 0;
    DECLARE v_plan_count BIGINT DEFAULT 0;
    DECLARE v_updated_count BIGINT DEFAULT 0;

    IF @employee_backfill_mode IS NULL THEN
        SET @employee_backfill_mode = 'FILL_NULL_ONLY';
    END IF;

    SELECT COUNT(*)
    INTO v_invalid_mode_count
    FROM (
        SELECT 'FILL_NULL_ONLY' AS allowed_mode
        UNION ALL SELECT 'REPAIR_NULL_AND_INVALID'
        UNION ALL SELECT 'REBUILD_ALL'
    ) allowed_modes
    WHERE allowed_modes.allowed_mode = @employee_backfill_mode;

    IF v_invalid_mode_count = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid @employee_backfill_mode. Allowed values: FILL_NULL_ONLY, REPAIR_NULL_AND_INVALID, REBUILD_ALL.';
    END IF;

    SELECT
        COUNT(*),
        SUM(CASE WHEN pm.`processed_by_employee_id` IS NULL THEN 1 ELSE 0 END),
        SUM(CASE WHEN pm.`processed_by_employee_id` IS NOT NULL THEN 1 ELSE 0 END)
    INTO
        v_total_package_movements,
        v_null_employee_rows,
        v_nonnull_employee_rows
    FROM `package_movement` pm;

    SELECT
        @employee_backfill_mode AS employee_backfill_mode,
        v_total_package_movements AS total_package_movement_rows,
        v_null_employee_rows AS rows_with_null_processed_by_employee_id,
        v_nonnull_employee_rows AS rows_with_nonnull_processed_by_employee_id;

    SELECT
        pft.`package_flow_type_id`,
        pft.`package_flow_type_name`
    FROM `package_flow_type` pft
    WHERE pft.`package_flow_type_name` IN ('B2C', 'P2P')
    ORDER BY pft.`package_flow_type_name`;

    SELECT
        ft.`facility_type_id`,
        ft.`facility_type_name`
    FROM `facility_type` ft
    WHERE ft.`facility_type_name` IN ('Post Office', 'Network Facilities', 'Mail Processing')
    ORDER BY ft.`facility_type_name`;

    SELECT
        dt.`department_type_id`,
        dt.`department_type_name`
    FROM `department_type` dt
    WHERE dt.`department_type_name` IN ('Retail Services', 'Logistics', 'Operations', 'Delivery')
    ORDER BY dt.`department_type_name`;

    SELECT
        met.`package_movement_event_type_id`,
        met.`event_type_name`,
        COUNT(*) AS movement_row_count
    FROM `package_movement` pm
    JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
    GROUP BY
        met.`package_movement_event_type_id`,
        met.`event_type_name`
    ORDER BY
        movement_row_count DESC,
        met.`package_movement_event_type_id`;

    SELECT COUNT(*)
    INTO v_trigger_count
    FROM `information_schema`.`triggers` trg
    WHERE trg.`trigger_schema` = DATABASE()
      AND trg.`event_object_table` = 'package_movement'
      AND trg.`event_manipulation` = 'UPDATE'
      AND trg.`action_timing` = 'BEFORE'
      AND trg.`trigger_name` = 'pl_beforeUpdatePackageMovementValidateBusinessRules';

    SELECT
        trg.`trigger_name`,
        trg.`action_timing`,
        trg.`event_manipulation`
    FROM `information_schema`.`triggers` trg
    WHERE trg.`trigger_schema` = DATABASE()
      AND trg.`event_object_table` = 'package_movement'
      AND trg.`event_manipulation` = 'UPDATE'
      AND trg.`action_timing` = 'BEFORE'
    ORDER BY trg.`trigger_name`;

    IF v_trigger_count <> 1 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'TODO VERIFY: expected BEFORE UPDATE trigger pl_beforeUpdatePackageMovementValidateBusinessRules was not found exactly once.';
    END IF;

    SELECT
        combo.`package_flow_type_id`,
        combo.`package_flow_type_name`,
        combo.`package_movement_event_type_id`,
        combo.`event_type_name`,
        pftype.`facility_type_id` AS processing_facility_type_id,
        pftype.`facility_type_name` AS processing_facility_type_name
    FROM (
        SELECT DISTINCT
            p.`package_flow_type_id`,
            pft.`package_flow_type_name`,
            pm.`package_movement_event_type_id`,
            met.`event_type_name`,
            CASE
                WHEN met.`event_type_name` = 'Sent To Facility'
                    THEN COALESCE(pm.`facility_id`, pm.`from_facility_id`)
                WHEN met.`event_type_name` IN ('Received At Facility', 'Arrived At Facility', 'Sorted At Facility')
                    THEN pm.`facility_id`
                ELSE COALESCE(pm.`facility_id`, pm.`from_facility_id`, pm.`to_facility_id`)
            END AS processing_facility_id
        FROM `package_movement` pm
        JOIN `package` p
            ON p.`package_id` = pm.`package_id`
        JOIN `package_flow_type` pft
            ON pft.`package_flow_type_id` = p.`package_flow_type_id`
        JOIN `package_movement_event_type` met
            ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
    ) combo
    LEFT JOIN `facility` pf
        ON pf.`facility_id` = combo.`processing_facility_id`
    LEFT JOIN `facility_type` pftype
        ON pftype.`facility_type_id` = pf.`facility_type_id`
    LEFT JOIN `package_movement_staffing_rule` pmsr
        ON pmsr.`package_flow_type_id` = combo.`package_flow_type_id`
       AND pmsr.`package_movement_event_type_id` = combo.`package_movement_event_type_id`
       AND pmsr.`facility_type_id` = pftype.`facility_type_id`
    WHERE combo.`processing_facility_id` IS NOT NULL
      AND pmsr.`package_flow_type_id` IS NULL
    ORDER BY
        combo.`package_flow_type_name`,
        combo.`event_type_name`,
        pftype.`facility_type_name`;

    SELECT COUNT(*)
    INTO v_rule_gap_count
    FROM (
        SELECT DISTINCT
            p.`package_flow_type_id`,
            pm.`package_movement_event_type_id`,
            pf.`facility_type_id`
        FROM `package_movement` pm
        JOIN `package` p
            ON p.`package_id` = pm.`package_id`
        JOIN `package_movement_event_type` met
            ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
        JOIN `facility` pf
            ON pf.`facility_id` = CASE
                WHEN met.`event_type_name` = 'Sent To Facility'
                    THEN COALESCE(pm.`facility_id`, pm.`from_facility_id`)
                WHEN met.`event_type_name` IN ('Received At Facility', 'Arrived At Facility', 'Sorted At Facility')
                    THEN pm.`facility_id`
                ELSE COALESCE(pm.`facility_id`, pm.`from_facility_id`, pm.`to_facility_id`)
            END
        LEFT JOIN `package_movement_staffing_rule` pmsr
            ON pmsr.`package_flow_type_id` = p.`package_flow_type_id`
           AND pmsr.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
           AND pmsr.`facility_type_id` = pf.`facility_type_id`
        WHERE pmsr.`package_flow_type_id` IS NULL
    ) gaps;

    SELECT
        pmsr.`package_flow_type_id`,
        pft.`package_flow_type_name`,
        pmsr.`package_movement_event_type_id`,
        met.`event_type_name`,
        pmsr.`facility_type_id`,
        ft.`facility_type_name`,
        pmsr.`required_department_type_id`,
        pmsr.`requires_employee`
    FROM `package_movement_staffing_rule` pmsr
    JOIN `package_flow_type` pft
        ON pft.`package_flow_type_id` = pmsr.`package_flow_type_id`
    JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = pmsr.`package_movement_event_type_id`
    JOIN `facility_type` ft
        ON ft.`facility_type_id` = pmsr.`facility_type_id`
    WHERE pmsr.`requires_employee` = 1
      AND pmsr.`required_department_type_id` IS NULL
    ORDER BY
        pft.`package_flow_type_name`,
        met.`event_type_name`,
        ft.`facility_type_name`;

    SELECT COUNT(*)
    INTO v_rule_missing_department_count
    FROM `package_movement_staffing_rule` pmsr
    WHERE pmsr.`requires_employee` = 1
      AND pmsr.`required_department_type_id` IS NULL;

    IF v_rule_gap_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Missing package_movement_staffing_rule coverage for current movement combinations.';
    END IF;

    IF v_rule_missing_department_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'package_movement_staffing_rule contains requires_employee = 1 rows with NULL required_department_type_id.';
    END IF;

    DROP TABLE IF EXISTS `package_movement_employee_backfill_target`;
    CREATE TABLE `package_movement_employee_backfill_target` (
        `package_movement_id` INT NOT NULL,
        `package_id` BINARY(16) NOT NULL,
        `package_flow_type_id` INT NOT NULL,
        `package_flow_type_name` VARCHAR(30) NOT NULL,
        `package_movement_event_type_id` INT NOT NULL,
        `event_type_name` VARCHAR(80) NOT NULL,
        `processing_facility_id` INT DEFAULT NULL,
        `processing_facility_type_id` INT DEFAULT NULL,
        `processing_facility_type_name` VARCHAR(80) DEFAULT NULL,
        `existing_processed_by_employee_id` INT DEFAULT NULL,
        `event_timestamp` DATETIME NOT NULL,
        `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY (`package_movement_id`),
        KEY `ix_pm_emp_backfill_target_processing_facility` (`processing_facility_id`),
        KEY `ix_pm_emp_backfill_target_flow` (`package_flow_type_id`),
        KEY `ix_pm_emp_backfill_target_event_type` (`package_movement_event_type_id`),
        KEY `ix_pm_emp_backfill_target_facility_type` (`processing_facility_type_id`),
        KEY `ix_pm_emp_backfill_target_existing_employee` (`existing_processed_by_employee_id`)
    ) ENGINE=InnoDB;

    INSERT INTO `package_movement_employee_backfill_target` (
        `package_movement_id`,
        `package_id`,
        `package_flow_type_id`,
        `package_flow_type_name`,
        `package_movement_event_type_id`,
        `event_type_name`,
        `processing_facility_id`,
        `processing_facility_type_id`,
        `processing_facility_type_name`,
        `existing_processed_by_employee_id`,
        `event_timestamp`
    )
    WITH movement_base AS (
        SELECT
            pm.`package_movement_id`,
            pm.`package_id`,
            p.`package_flow_type_id`,
            pft.`package_flow_type_name`,
            pm.`package_movement_event_type_id`,
            met.`event_type_name`,
            pm.`facility_id`,
            pm.`from_facility_id`,
            pm.`to_facility_id`,
            pm.`processed_by_employee_id` AS existing_processed_by_employee_id,
            pm.`event_timestamp`,
            CASE
                WHEN met.`event_type_name` = 'Sent To Facility'
                    THEN COALESCE(pm.`facility_id`, pm.`from_facility_id`)
                WHEN met.`event_type_name` IN ('Received At Facility', 'Arrived At Facility', 'Sorted At Facility')
                    THEN pm.`facility_id`
                ELSE COALESCE(pm.`facility_id`, pm.`from_facility_id`, pm.`to_facility_id`)
            END AS processing_facility_id
        FROM `package_movement` pm
        JOIN `package` p
            ON p.`package_id` = pm.`package_id`
        JOIN `package_flow_type` pft
            ON pft.`package_flow_type_id` = p.`package_flow_type_id`
        JOIN `package_movement_event_type` met
            ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
    ),
    movement_with_rules AS (
        SELECT
            mb.*,
            pf.`facility_type_id` AS processing_facility_type_id,
            pftype.`facility_type_name` AS processing_facility_type_name,
            pmsr.`required_department_type_id`,
            pmsr.`requires_employee`,
            ee.`employee_id` AS existing_employee_exists_id,
            ed.`facility_id` AS existing_employee_facility_id,
            ed.`department_type_id` AS existing_employee_department_type_id
        FROM movement_base mb
        LEFT JOIN `facility` pf
            ON pf.`facility_id` = mb.`processing_facility_id`
        LEFT JOIN `facility_type` pftype
            ON pftype.`facility_type_id` = pf.`facility_type_id`
        LEFT JOIN `package_movement_staffing_rule` pmsr
            ON pmsr.`package_flow_type_id` = mb.`package_flow_type_id`
           AND pmsr.`package_movement_event_type_id` = mb.`package_movement_event_type_id`
           AND pmsr.`facility_type_id` = pf.`facility_type_id`
        LEFT JOIN `employee` ee
            ON ee.`employee_id` = mb.`existing_processed_by_employee_id`
        LEFT JOIN `departments` ed
            ON ed.`department_id` = ee.`department_id`
    )
    SELECT
        mwr.`package_movement_id`,
        mwr.`package_id`,
        mwr.`package_flow_type_id`,
        mwr.`package_flow_type_name`,
        mwr.`package_movement_event_type_id`,
        mwr.`event_type_name`,
        mwr.`processing_facility_id`,
        mwr.`processing_facility_type_id`,
        mwr.`processing_facility_type_name`,
        mwr.`existing_processed_by_employee_id`,
        mwr.`event_timestamp`
    FROM movement_with_rules mwr
    WHERE COALESCE(mwr.`requires_employee`, 0) = 1
      AND (
            (@employee_backfill_mode = 'FILL_NULL_ONLY' AND mwr.`existing_processed_by_employee_id` IS NULL)
         OR (@employee_backfill_mode = 'REPAIR_NULL_AND_INVALID' AND (
                mwr.`existing_processed_by_employee_id` IS NULL
                OR mwr.`existing_employee_exists_id` IS NULL
                OR mwr.`existing_employee_facility_id` <> mwr.`processing_facility_id`
                OR mwr.`existing_employee_department_type_id` <> mwr.`required_department_type_id`
            ))
         OR (@employee_backfill_mode = 'REBUILD_ALL')
      );

    SELECT COUNT(*)
    INTO v_target_count
    FROM `package_movement_employee_backfill_target`;

    SELECT
        COUNT(*) AS target_row_count,
        MIN(`event_timestamp`) AS earliest_target_event_timestamp,
        MAX(`event_timestamp`) AS latest_target_event_timestamp
    FROM `package_movement_employee_backfill_target`;

    SELECT
        t.`package_flow_type_name`,
        t.`event_type_name`,
        t.`processing_facility_type_name`,
        COUNT(*) AS target_row_count
    FROM `package_movement_employee_backfill_target` t
    GROUP BY
        t.`package_flow_type_name`,
        t.`event_type_name`,
        t.`processing_facility_type_name`
    ORDER BY
        target_row_count DESC,
        t.`package_flow_type_name`,
        t.`event_type_name`,
        t.`processing_facility_type_name`;

    SELECT
        t.`package_movement_id`,
        HEX(t.`package_id`) AS package_id_hex,
        t.`event_type_name`,
        pm.`facility_id` AS package_movement_facility_id,
        t.`processing_facility_id`
    FROM `package_movement_employee_backfill_target` t
    JOIN `package_movement` pm
        ON pm.`package_movement_id` = t.`package_movement_id`
    WHERE t.`processing_facility_id` IS NULL
       OR pm.`facility_id` IS NULL
       OR t.`processing_facility_id` <> pm.`facility_id`
    ORDER BY t.`package_movement_id`
    LIMIT 50;

    SELECT COUNT(*)
    INTO v_missing_processing_facility_count
    FROM `package_movement_employee_backfill_target` t
    WHERE t.`processing_facility_id` IS NULL;

    SELECT COUNT(*)
    INTO v_processing_facility_mismatch_count
    FROM `package_movement_employee_backfill_target` t
    JOIN `package_movement` pm
        ON pm.`package_movement_id` = t.`package_movement_id`
    WHERE t.`processing_facility_id` IS NOT NULL
      AND pm.`facility_id` IS NOT NULL
      AND t.`processing_facility_id` <> pm.`facility_id`;

    IF v_missing_processing_facility_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Target set contains rows with NULL processing_facility_id.';
    END IF;

    IF v_processing_facility_mismatch_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Target set contains rows where processing_facility_id does not match package_movement.facility_id.';
    END IF;

    DROP TABLE IF EXISTS `package_movement_employee_required_rule`;
    CREATE TABLE `package_movement_employee_required_rule` (
        `package_movement_id` INT NOT NULL,
        `package_id` BINARY(16) NOT NULL,
        `package_flow_type_id` INT NOT NULL,
        `package_flow_type_name` VARCHAR(30) NOT NULL,
        `package_movement_event_type_id` INT NOT NULL,
        `event_type_name` VARCHAR(80) NOT NULL,
        `processing_facility_id` INT NOT NULL,
        `processing_facility_type_id` INT DEFAULT NULL,
        `processing_facility_type_name` VARCHAR(80) DEFAULT NULL,
        `existing_processed_by_employee_id` INT DEFAULT NULL,
        `event_timestamp` DATETIME NOT NULL,
        `required_department_type_id` INT DEFAULT NULL,
        `required_department_type_name` VARCHAR(50) DEFAULT NULL,
        `requires_employee` TINYINT(1) NOT NULL DEFAULT 0,
        `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY (`package_movement_id`),
        KEY `ix_pm_emp_required_rule_facility_dept` (`processing_facility_id`, `required_department_type_id`),
        KEY `ix_pm_emp_required_rule_flow_event` (`package_flow_type_id`, `package_movement_event_type_id`)
    ) ENGINE=InnoDB;

    INSERT INTO `package_movement_employee_required_rule` (
        `package_movement_id`,
        `package_id`,
        `package_flow_type_id`,
        `package_flow_type_name`,
        `package_movement_event_type_id`,
        `event_type_name`,
        `processing_facility_id`,
        `processing_facility_type_id`,
        `processing_facility_type_name`,
        `existing_processed_by_employee_id`,
        `event_timestamp`,
        `required_department_type_id`,
        `required_department_type_name`,
        `requires_employee`
    )
    SELECT
        t.`package_movement_id`,
        t.`package_id`,
        t.`package_flow_type_id`,
        t.`package_flow_type_name`,
        t.`package_movement_event_type_id`,
        t.`event_type_name`,
        t.`processing_facility_id`,
        t.`processing_facility_type_id`,
        t.`processing_facility_type_name`,
        t.`existing_processed_by_employee_id`,
        t.`event_timestamp`,
        pmsr.`required_department_type_id`,
        dt.`department_type_name`,
        COALESCE(pmsr.`requires_employee`, 0)
    FROM `package_movement_employee_backfill_target` t
    LEFT JOIN `package_movement_staffing_rule` pmsr
        ON pmsr.`package_flow_type_id` = t.`package_flow_type_id`
       AND pmsr.`package_movement_event_type_id` = t.`package_movement_event_type_id`
       AND pmsr.`facility_type_id` = t.`processing_facility_type_id`
    LEFT JOIN `department_type` dt
        ON dt.`department_type_id` = pmsr.`required_department_type_id`;

    SELECT
        r.`package_movement_id`,
        HEX(r.`package_id`) AS package_id_hex,
        r.`package_flow_type_name`,
        r.`event_type_name`,
        r.`processing_facility_type_name`,
        r.`requires_employee`,
        r.`required_department_type_id`,
        r.`required_department_type_name`
    FROM `package_movement_employee_required_rule` r
    WHERE r.`requires_employee` = 0
       OR r.`required_department_type_id` IS NULL
    ORDER BY r.`package_movement_id`
    LIMIT 50;

    SELECT COUNT(*)
    INTO v_missing_required_rule_stage_count
    FROM `package_movement_employee_required_rule` r
    WHERE r.`requires_employee` <> 1;

    SELECT COUNT(*)
    INTO v_missing_required_department_stage_count
    FROM `package_movement_employee_required_rule` r
    WHERE r.`requires_employee` = 1
      AND r.`required_department_type_id` IS NULL;

    IF v_missing_required_rule_stage_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Target movements are missing a requires_employee = 1 staffing rule in the required-rule stage.';
    END IF;

    IF v_missing_required_department_stage_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Target movements requiring employees have NULL required_department_type_id in the required-rule stage.';
    END IF;

    DROP TABLE IF EXISTS `package_movement_employee_eligible_pool`;
    CREATE TABLE `package_movement_employee_eligible_pool` (
        `employee_id` INT NOT NULL,
        `department_id` INT NOT NULL,
        `facility_id` INT NOT NULL,
        `department_type_id` INT NOT NULL,
        `employee_rank` INT NOT NULL,
        `employee_count` INT NOT NULL,
        `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY (`employee_id`),
        KEY `ix_pm_emp_pool_facility_dept_rank` (`facility_id`, `department_type_id`, `employee_rank`),
        KEY `ix_pm_emp_pool_department` (`department_id`)
    ) ENGINE=InnoDB;

    INSERT INTO `package_movement_employee_eligible_pool` (
        `employee_id`,
        `department_id`,
        `facility_id`,
        `department_type_id`,
        `employee_rank`,
        `employee_count`
    )
    WITH needed_pairs AS (
        SELECT DISTINCT
            r.`processing_facility_id` AS facility_id,
            r.`required_department_type_id` AS department_type_id
        FROM `package_movement_employee_required_rule` r
        WHERE r.`requires_employee` = 1
          AND r.`required_department_type_id` IS NOT NULL
    ),
    employee_pool AS (
        SELECT
            e.`employee_id`,
            d.`department_id`,
            d.`facility_id`,
            d.`department_type_id`,
            ROW_NUMBER() OVER (
                PARTITION BY d.`facility_id`, d.`department_type_id`
                ORDER BY e.`employee_id`
            ) AS employee_rank,
            COUNT(*) OVER (
                PARTITION BY d.`facility_id`, d.`department_type_id`
            ) AS employee_count
        FROM `employee` e
        JOIN `departments` d
            ON d.`department_id` = e.`department_id`
        JOIN needed_pairs np
            ON np.`facility_id` = d.`facility_id`
           AND np.`department_type_id` = d.`department_type_id`
    )
    SELECT
        ep.`employee_id`,
        ep.`department_id`,
        ep.`facility_id`,
        ep.`department_type_id`,
        ep.`employee_rank`,
        ep.`employee_count`
    FROM employee_pool ep;

    SELECT
        r.`processing_facility_id`,
        f.`facility_name`,
        r.`required_department_type_id`,
        r.`required_department_type_name`,
        COUNT(*) AS movement_count_needing_employee
    FROM `package_movement_employee_required_rule` r
    LEFT JOIN `facility` f
        ON f.`facility_id` = r.`processing_facility_id`
    LEFT JOIN `package_movement_employee_eligible_pool` ep
        ON ep.`facility_id` = r.`processing_facility_id`
       AND ep.`department_type_id` = r.`required_department_type_id`
    WHERE r.`requires_employee` = 1
      AND ep.`employee_id` IS NULL
    GROUP BY
        r.`processing_facility_id`,
        f.`facility_name`,
        r.`required_department_type_id`,
        r.`required_department_type_name`
    ORDER BY movement_count_needing_employee DESC;

    SELECT COUNT(*)
    INTO v_missing_eligible_employee_count
    FROM `package_movement_employee_required_rule` r
    LEFT JOIN `package_movement_employee_eligible_pool` ep
        ON ep.`facility_id` = r.`processing_facility_id`
       AND ep.`department_type_id` = r.`required_department_type_id`
    WHERE r.`requires_employee` = 1
      AND ep.`employee_id` IS NULL;

    IF v_missing_eligible_employee_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'At least one processing facility / department type pair has no eligible employees.';
    END IF;

    DROP TABLE IF EXISTS `package_movement_employee_backfill_plan`;
    CREATE TABLE `package_movement_employee_backfill_plan` (
        `package_movement_id` INT NOT NULL,
        `package_id` BINARY(16) NOT NULL,
        `package_flow_type_id` INT NOT NULL,
        `package_flow_type_name` VARCHAR(30) NOT NULL,
        `package_movement_event_type_id` INT NOT NULL,
        `event_type_name` VARCHAR(80) NOT NULL,
        `processing_facility_id` INT NOT NULL,
        `processing_facility_type_id` INT DEFAULT NULL,
        `processing_facility_type_name` VARCHAR(80) DEFAULT NULL,
        `required_department_type_id` INT NOT NULL,
        `required_department_type_name` VARCHAR(50) DEFAULT NULL,
        `selected_department_id` INT NOT NULL,
        `selected_employee_id` INT NOT NULL,
        `employee_rank` INT NOT NULL,
        `employee_count` INT NOT NULL,
        `movement_rank` INT NOT NULL,
        `assignment_method` VARCHAR(80) NOT NULL,
        `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY (`package_movement_id`),
        KEY `ix_pm_emp_backfill_plan_employee` (`selected_employee_id`),
        KEY `ix_pm_emp_backfill_plan_facility_dept` (`processing_facility_id`, `required_department_type_id`),
        KEY `ix_pm_emp_backfill_plan_department` (`selected_department_id`)
    ) ENGINE=InnoDB;

    INSERT INTO `package_movement_employee_backfill_plan` (
        `package_movement_id`,
        `package_id`,
        `package_flow_type_id`,
        `package_flow_type_name`,
        `package_movement_event_type_id`,
        `event_type_name`,
        `processing_facility_id`,
        `processing_facility_type_id`,
        `processing_facility_type_name`,
        `required_department_type_id`,
        `required_department_type_name`,
        `selected_department_id`,
        `selected_employee_id`,
        `employee_rank`,
        `employee_count`,
        `movement_rank`,
        `assignment_method`
    )
    WITH ranked_movements AS (
        SELECT
            r.*,
            ROW_NUMBER() OVER (
                PARTITION BY r.`processing_facility_id`, r.`required_department_type_id`
                ORDER BY r.`event_timestamp`, r.`package_movement_id`
            ) AS movement_rank
        FROM `package_movement_employee_required_rule` r
        WHERE r.`requires_employee` = 1
    )
    SELECT
        rm.`package_movement_id`,
        rm.`package_id`,
        rm.`package_flow_type_id`,
        rm.`package_flow_type_name`,
        rm.`package_movement_event_type_id`,
        rm.`event_type_name`,
        rm.`processing_facility_id`,
        rm.`processing_facility_type_id`,
        rm.`processing_facility_type_name`,
        rm.`required_department_type_id`,
        rm.`required_department_type_name`,
        ep.`department_id` AS selected_department_id,
        ep.`employee_id` AS selected_employee_id,
        ep.`employee_rank`,
        ep.`employee_count`,
        rm.`movement_rank`,
        'ROUND_ROBIN_BY_FACILITY_DEPARTMENT' AS assignment_method
    FROM ranked_movements rm
    JOIN `package_movement_employee_eligible_pool` ep
        ON ep.`facility_id` = rm.`processing_facility_id`
       AND ep.`department_type_id` = rm.`required_department_type_id`
       AND ep.`employee_rank` = MOD(rm.`movement_rank` - 1, ep.`employee_count`) + 1;

    SELECT COUNT(*)
    INTO v_plan_count
    FROM `package_movement_employee_backfill_plan`;

    SELECT
        v_target_count AS target_row_count,
        v_plan_count AS assignment_plan_row_count;

    SELECT
        r.`package_movement_id`,
        HEX(r.`package_id`) AS package_id_hex,
        r.`package_flow_type_name`,
        r.`event_type_name`,
        r.`processing_facility_id`,
        r.`required_department_type_name`
    FROM `package_movement_employee_required_rule` r
    LEFT JOIN `package_movement_employee_backfill_plan` plan
        ON plan.`package_movement_id` = r.`package_movement_id`
    WHERE plan.`package_movement_id` IS NULL
    ORDER BY r.`package_movement_id`
    LIMIT 50;

    SELECT
        plan.`package_movement_id`,
        HEX(plan.`package_id`) AS package_id_hex,
        plan.`processing_facility_id`,
        f.`facility_name`,
        plan.`required_department_type_name`,
        plan.`selected_employee_id`,
        epool.`facility_id` AS employee_facility_id,
        epool.`department_type_id` AS employee_department_type_id
    FROM `package_movement_employee_backfill_plan` plan
    LEFT JOIN `package_movement_employee_eligible_pool` epool
        ON epool.`employee_id` = plan.`selected_employee_id`
    LEFT JOIN `facility` f
        ON f.`facility_id` = plan.`processing_facility_id`
    WHERE epool.`employee_id` IS NULL
       OR epool.`facility_id` <> plan.`processing_facility_id`
       OR epool.`department_type_id` <> plan.`required_department_type_id`
    ORDER BY plan.`package_movement_id`
    LIMIT 50;

    SELECT COUNT(*)
    INTO v_invalid_assignment_count
    FROM `package_movement_employee_backfill_plan` plan
    LEFT JOIN `package_movement_employee_eligible_pool` epool
        ON epool.`employee_id` = plan.`selected_employee_id`
    WHERE epool.`employee_id` IS NULL
       OR epool.`facility_id` <> plan.`processing_facility_id`
       OR epool.`department_type_id` <> plan.`required_department_type_id`;

    IF v_plan_count <> v_target_count THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Assignment plan row count does not match target row count.';
    END IF;

    IF v_invalid_assignment_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Assignment plan contains invalid employee assignments.';
    END IF;

    SELECT
        plan.`package_flow_type_name`,
        plan.`event_type_name`,
        plan.`processing_facility_type_name`,
        plan.`required_department_type_name`,
        COUNT(*) AS assigned_movement_count
    FROM `package_movement_employee_backfill_plan` plan
    GROUP BY
        plan.`package_flow_type_name`,
        plan.`event_type_name`,
        plan.`processing_facility_type_name`,
        plan.`required_department_type_name`
    ORDER BY
        assigned_movement_count DESC,
        plan.`package_flow_type_name`,
        plan.`event_type_name`,
        plan.`processing_facility_type_name`,
        plan.`required_department_type_name`;

    SELECT
        plan.`processing_facility_id`,
        f.`facility_name`,
        plan.`required_department_type_name`,
        plan.`selected_employee_id`,
        COUNT(*) AS assigned_movement_count
    FROM `package_movement_employee_backfill_plan` plan
    LEFT JOIN `facility` f
        ON f.`facility_id` = plan.`processing_facility_id`
    GROUP BY
        plan.`processing_facility_id`,
        f.`facility_name`,
        plan.`required_department_type_name`,
        plan.`selected_employee_id`
    ORDER BY
        plan.`processing_facility_id`,
        plan.`required_department_type_name`,
        assigned_movement_count DESC,
        plan.`selected_employee_id`;

    SET @allow_package_movement_employee_backfill = 1;

    UPDATE `package_movement` pm
    JOIN `package_movement_employee_backfill_plan` plan
        ON plan.`package_movement_id` = pm.`package_movement_id`
    SET pm.`processed_by_employee_id` = plan.`selected_employee_id`
    WHERE NOT (pm.`processed_by_employee_id` <=> plan.`selected_employee_id`);

    SET v_updated_count = ROW_COUNT();

    SET @allow_package_movement_employee_backfill = NULL;

    SELECT v_updated_count AS updated_row_count;

    SELECT
        COUNT(*) AS remaining_null_processed_by_employee_id_in_target_scope
    FROM `package_movement` pm
    JOIN `package_movement_employee_backfill_target` t
        ON t.`package_movement_id` = pm.`package_movement_id`
    WHERE pm.`processed_by_employee_id` IS NULL;

    SELECT
        pm.`package_movement_id`,
        HEX(pm.`package_id`) AS package_id_hex,
        pm.`processed_by_employee_id`
    FROM `package_movement` pm
    JOIN `package_movement_employee_backfill_target` t
        ON t.`package_movement_id` = pm.`package_movement_id`
    LEFT JOIN `employee` e
        ON e.`employee_id` = pm.`processed_by_employee_id`
    WHERE pm.`processed_by_employee_id` IS NULL
       OR e.`employee_id` IS NULL
    ORDER BY pm.`package_movement_id`
    LIMIT 50;

    SELECT
        pm.`package_movement_id`,
        HEX(pm.`package_id`) AS package_id_hex,
        r.`event_type_name`,
        pm.`facility_id` AS package_movement_facility_id,
        d.`facility_id` AS employee_facility_id,
        dt.`department_type_name` AS employee_department_type_name,
        r.`required_department_type_name`
    FROM `package_movement` pm
    JOIN `package_movement_employee_required_rule` r
        ON r.`package_movement_id` = pm.`package_movement_id`
    LEFT JOIN `employee` e
        ON e.`employee_id` = pm.`processed_by_employee_id`
    LEFT JOIN `departments` d
        ON d.`department_id` = e.`department_id`
    LEFT JOIN `department_type` dt
        ON dt.`department_type_id` = d.`department_type_id`
    WHERE e.`employee_id` IS NULL
       OR d.`facility_id` <> r.`processing_facility_id`
       OR d.`department_type_id` <> r.`required_department_type_id`
    ORDER BY pm.`package_movement_id`
    LIMIT 50;

    SELECT
        plan.`package_movement_id`,
        HEX(plan.`package_id`) AS package_id_hex,
        plan.`selected_employee_id`,
        pm.`processed_by_employee_id`
    FROM `package_movement_employee_backfill_plan` plan
    LEFT JOIN `package_movement` pm
        ON pm.`package_movement_id` = plan.`package_movement_id`
    WHERE pm.`processed_by_employee_id` <> plan.`selected_employee_id`
       OR pm.`processed_by_employee_id` IS NULL
    ORDER BY plan.`package_movement_id`
    LIMIT 50;

    SELECT
        pm.`package_flow_type_name`,
        pm.`event_type_name`,
        pm.`processing_facility_type_name`,
        pm.`required_department_type_name`,
        COUNT(*) AS final_assigned_movement_count
    FROM `package_movement_employee_backfill_plan` pm
    GROUP BY
        pm.`package_flow_type_name`,
        pm.`event_type_name`,
        pm.`processing_facility_type_name`,
        pm.`required_department_type_name`
    ORDER BY
        final_assigned_movement_count DESC,
        pm.`package_flow_type_name`,
        pm.`event_type_name`,
        pm.`processing_facility_type_name`,
        pm.`required_department_type_name`;

    SELECT
        plan.`processing_facility_id`,
        f.`facility_name`,
        plan.`required_department_type_name`,
        pm.`processed_by_employee_id`,
        COUNT(*) AS final_employee_workload
    FROM `package_movement` pm
    JOIN `package_movement_employee_backfill_plan` plan
        ON plan.`package_movement_id` = pm.`package_movement_id`
    LEFT JOIN `facility` f
        ON f.`facility_id` = plan.`processing_facility_id`
    GROUP BY
        plan.`processing_facility_id`,
        f.`facility_name`,
        plan.`required_department_type_name`,
        pm.`processed_by_employee_id`
    ORDER BY
        plan.`processing_facility_id`,
        plan.`required_department_type_name`,
        final_employee_workload DESC,
        pm.`processed_by_employee_id`;
END $$

CALL `pkg_backfill_package_movement_employees`() $$
DROP PROCEDURE IF EXISTS `pkg_backfill_package_movement_employees` $$

DELIMITER ;
