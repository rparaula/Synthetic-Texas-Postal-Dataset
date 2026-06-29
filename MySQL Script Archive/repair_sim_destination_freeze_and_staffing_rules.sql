USE `postal_bi_system`;

/*
  repair_sim_destination_freeze_and_staffing_rules.sql

  Purpose:
    - diagnose the latest simulation batch
    - repair premature AT_PLANNED_DESTINATION freeze rows
    - patch destination-completion logic so Sent To Facility is never treated as complete
    - report missing staffing-rule coverage
    - insert only safe middle-mile staffing-rule combinations when the required lookup names exist

  Safety:
    - does not delete from package, package_movement, facility, employee, incident, refunds,
      shipping_cost, or lookup tables
    - repairs only simulation control/staging rows
    - recreates only the affected procedures
    - leaves simulation continuation commented out
*/

SET @target_batch_id := (
    SELECT MAX(`batch_id`)
    FROM `sim_lifecycle_batch`
);

SET @has_is_middle_mile_complete := (
    SELECT COUNT(*)
    FROM `information_schema`.`columns` c
    WHERE c.`table_schema` = DATABASE()
      AND c.`table_name` = 'sim_package_latest_snapshot'
      AND c.`column_name` = 'is_middle_mile_complete'
);

SELECT
    'LATEST_BATCH' AS `report_section`,
    b.*
FROM `sim_lifecycle_batch` b
WHERE b.`batch_id` = @target_batch_id;

SELECT
    'FREEZE_COUNTS_BY_REASON' AS `report_section`,
    f.`freeze_reason`,
    COUNT(*) AS `package_count`
FROM `sim_package_freeze_plan` f
WHERE f.`batch_id` = @target_batch_id
GROUP BY f.`freeze_reason`
ORDER BY `package_count` DESC, f.`freeze_reason`;

SELECT
    'FREEZE_COUNTS_BY_REASON_EVENT_STATUS' AS `report_section`,
    f.`freeze_reason`,
    s.`latest_event_type_name`,
    s.`latest_status_name`,
    COUNT(*) AS `package_count`
FROM `sim_package_freeze_plan` f
JOIN `sim_package_latest_snapshot` s
    ON s.`batch_id` = f.`batch_id`
   AND s.`package_id` = f.`package_id`
WHERE f.`batch_id` = @target_batch_id
GROUP BY
    f.`freeze_reason`,
    s.`latest_event_type_name`,
    s.`latest_status_name`
ORDER BY
    `package_count` DESC,
    f.`freeze_reason`,
    s.`latest_event_type_name`,
    s.`latest_status_name`;

SELECT
    'INVALID_MOVEMENT_PLANS_BY_ERROR' AS `report_section`,
    mp.`validation_error`,
    COUNT(*) AS `row_count`
FROM `sim_package_movement_plan` mp
WHERE mp.`batch_id` = @target_batch_id
  AND mp.`plan_status` = 'INVALID'
GROUP BY mp.`validation_error`
ORDER BY `row_count` DESC, mp.`validation_error`;

SELECT
    'STAFFING_RELATED_INVALIDS' AS `report_section`,
    pft.`package_flow_type_name`,
    mp.`planned_event_type_name`,
    ft.`facility_type_name`,
    pmsr.`required_department_type_id`,
    dt.`department_type_name`,
    COUNT(*) AS `failed_count`
FROM `sim_package_movement_plan` mp
JOIN `package` p
    ON p.`package_id` = mp.`package_id`
JOIN `package_flow_type` pft
    ON pft.`package_flow_type_id` = p.`package_flow_type_id`
LEFT JOIN `facility` pf
    ON pf.`facility_id` = mp.`planned_facility_id`
LEFT JOIN `facility_type` ft
    ON ft.`facility_type_id` = pf.`facility_type_id`
LEFT JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = mp.`planned_event_type_id`
LEFT JOIN `package_movement_staffing_rule` pmsr
    ON pmsr.`package_flow_type_id` = p.`package_flow_type_id`
   AND pmsr.`package_movement_event_type_id` = mp.`planned_event_type_id`
   AND pmsr.`facility_type_id` = pf.`facility_type_id`
LEFT JOIN `department_type` dt
    ON dt.`department_type_id` = pmsr.`required_department_type_id`
WHERE mp.`batch_id` = @target_batch_id
  AND mp.`plan_status` = 'INVALID'
  AND (
      mp.`validation_error` LIKE '%staffing%'
      OR mp.`validation_error` LIKE '%employee%'
      OR mp.`validation_error` LIKE '%department%'
  )
GROUP BY
    pft.`package_flow_type_name`,
    mp.`planned_event_type_name`,
    ft.`facility_type_name`,
    pmsr.`required_department_type_id`,
    dt.`department_type_name`
ORDER BY `failed_count` DESC,
         pft.`package_flow_type_name`,
         mp.`planned_event_type_name`,
         ft.`facility_type_name`;

SELECT
    'EXISTING_STAFFING_RULE_COVERAGE' AS `report_section`,
    pft.`package_flow_type_name`,
    met.`event_type_name`,
    ft.`facility_type_name`,
    dt.`department_type_name`,
    pmsr.`requires_employee`
FROM `package_movement_staffing_rule` pmsr
JOIN `package_flow_type` pft
    ON pft.`package_flow_type_id` = pmsr.`package_flow_type_id`
JOIN `package_movement_event_type` met
    ON met.`package_movement_event_type_id` = pmsr.`package_movement_event_type_id`
JOIN `facility_type` ft
    ON ft.`facility_type_id` = pmsr.`facility_type_id`
LEFT JOIN `department_type` dt
    ON dt.`department_type_id` = pmsr.`required_department_type_id`
ORDER BY
    pft.`package_flow_type_name`,
    met.`event_type_name`,
         ft.`facility_type_name`,
         dt.`department_type_name`;

/* ------------------------------------------------------------------------- */
/* Repair premature AT_PLANNED_DESTINATION freezes for latest batch.         */
/* ------------------------------------------------------------------------- */

DROP TEMPORARY TABLE IF EXISTS `tmp_premature_destination_freeze_repair`;
CREATE TEMPORARY TABLE `tmp_premature_destination_freeze_repair` (
    `batch_id` BIGINT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    PRIMARY KEY (`batch_id`, `package_id`)
) ENGINE=InnoDB;

INSERT INTO `tmp_premature_destination_freeze_repair` (
    `batch_id`,
    `package_id`
)
SELECT DISTINCT
    f.`batch_id`,
    f.`package_id`
FROM `sim_package_freeze_plan` f
JOIN `sim_package_latest_snapshot` s
    ON s.`batch_id` = f.`batch_id`
   AND s.`package_id` = f.`package_id`
WHERE f.`batch_id` = @target_batch_id
  AND f.`freeze_reason` = 'AT_PLANNED_DESTINATION'
  AND s.`latest_event_type_name` = 'Sent To Facility';

DELETE f
FROM `sim_package_freeze_plan` f
JOIN `tmp_premature_destination_freeze_repair` r
    ON r.`batch_id` = f.`batch_id`
   AND r.`package_id` = f.`package_id`
WHERE f.`freeze_reason` = 'AT_PLANNED_DESTINATION';

/* Reset completion flag only if the column actually exists. */
SET @sql_reset_completion_flag := IF(
    @has_is_middle_mile_complete > 0,
    CONCAT(
        'UPDATE `sim_package_latest_snapshot` s ',
        'SET s.`is_middle_mile_complete` = 0 ',
        'WHERE s.`batch_id` = ', @target_batch_id, ' ',
        '  AND EXISTS (',
        '      SELECT 1 ',
        '      FROM `tmp_premature_destination_freeze_repair` r ',
        '      WHERE r.`batch_id` = s.`batch_id` ',
        '        AND r.`package_id` = s.`package_id`',
        '  )'
    ),
    'SELECT ''sim_package_latest_snapshot.is_middle_mile_complete does not exist in this schema; skipped completion-flag reset.'' AS note'
);
PREPARE stmt_reset_completion_flag FROM @sql_reset_completion_flag;
EXECUTE stmt_reset_completion_flag;
DEALLOCATE PREPARE stmt_reset_completion_flag;

SELECT
    'PREMATURE_DESTINATION_FREEZE_REPAIR_COUNTS' AS `report_section`,
    COUNT(*) AS `repaired_package_count`
FROM `tmp_premature_destination_freeze_repair`;

/* ------------------------------------------------------------------------- */
/* Insert safe middle-mile staffing rules when the exact lookup names exist. */
/* ------------------------------------------------------------------------- */

INSERT INTO `package_movement_staffing_rule` (
    `package_flow_type_id`,
    `package_movement_event_type_id`,
    `facility_type_id`,
    `required_department_type_id`,
    `requires_employee`
)
SELECT
    pft.`package_flow_type_id`,
    met.`package_movement_event_type_id`,
    ft.`facility_type_id`,
    dt.`department_type_id`,
    1
FROM (
    SELECT 'B2C' AS `package_flow_type_name`
    UNION ALL
    SELECT 'P2P'
) flows
JOIN `package_flow_type` pft
    ON pft.`package_flow_type_name` = flows.`package_flow_type_name`
   AND pft.`is_active` = 1
JOIN (
    SELECT 'Arrived At Facility' AS `event_type_name`, 'Post Office' AS `facility_type_name`, 'Logistics' AS `department_type_name`
    UNION ALL SELECT 'Arrived At Facility', 'Network Facility', 'Logistics'
    UNION ALL SELECT 'Arrived At Facility', 'Mail Processing', 'Logistics'
    UNION ALL SELECT 'Sorted At Facility', 'Post Office', 'Logistics'
    UNION ALL SELECT 'Sorted At Facility', 'Network Facility', 'Operations'
    UNION ALL SELECT 'Sorted At Facility', 'Mail Processing', 'Operations'
    UNION ALL SELECT 'Sent To Facility', 'Post Office', 'Logistics'
    UNION ALL SELECT 'Sent To Facility', 'Network Facility', 'Logistics'
    UNION ALL SELECT 'Sent To Facility', 'Mail Processing', 'Logistics'
) combos
JOIN `package_movement_event_type` met
    ON met.`event_type_name` = combos.`event_type_name`
   AND met.`is_active` = 1
JOIN `facility_type` ft
    ON ft.`facility_type_name` = combos.`facility_type_name`
   AND ft.`is_active` = 1
JOIN `department_type` dt
    ON dt.`department_type_name` = combos.`department_type_name`
   AND dt.`is_active` = 1
WHERE NOT EXISTS (
    SELECT 1
    FROM `package_movement_staffing_rule` pmsr
    WHERE pmsr.`package_flow_type_id` = pft.`package_flow_type_id`
      AND pmsr.`package_movement_event_type_id` = met.`package_movement_event_type_id`
      AND pmsr.`facility_type_id` = ft.`facility_type_id`
);

/* ------------------------------------------------------------------------- */
/* Patch destination completion procedure.                                   */
/* ------------------------------------------------------------------------- */

DROP PROCEDURE IF EXISTS `sim_MarkMiddleMileCompletePackages`;
DROP PROCEDURE IF EXISTS `sim_RunMiddleMileLifecycleBatch`;

DELIMITER $$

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
        'Latest movement is Sorted At Facility at the planned destination facility.'
    FROM `sim_package_latest_snapshot` s
    WHERE s.`batch_id` = p_batch_id
      AND s.`is_final_or_excluded` = 0
      AND s.`planned_destination_facility_id` IS NOT NULL
      AND s.`latest_facility_id` = s.`planned_destination_facility_id`
      AND s.`latest_event_type_name` = 'Sorted At Facility';
END $$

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
    DECLARE v_signal_message VARCHAR(500) DEFAULT NULL;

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
        SET v_signal_message = 'p_incident_rate must be between 0.0001 and 0.0003.';
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = v_signal_message;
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
        CALL `sim_SelectIncidentCandidatesForPhase`(v_batch_id, v_phase, p_incident_rate);
        CALL `sim_MarkMiddleMileCompletePackages`(v_batch_id, v_phase);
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
        CALL `sim_MarkMiddleMileCompletePackages`(v_batch_id, v_phase);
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
/* Post-repair validation queries.                                           */
/* ------------------------------------------------------------------------- */

SELECT
    'POST_REPAIR_DESTINATION_FREEZE_CHECK' AS `report_section`,
    f.`freeze_reason`,
    s.`latest_event_type_name`,
    s.`latest_status_name`,
    COUNT(*) AS `package_count`
FROM `sim_package_freeze_plan` f
JOIN `sim_package_latest_snapshot` s
    ON s.`batch_id` = f.`batch_id`
   AND s.`package_id` = f.`package_id`
WHERE f.`batch_id` = @target_batch_id
  AND f.`freeze_reason` = 'AT_PLANNED_DESTINATION'
GROUP BY
    f.`freeze_reason`,
    s.`latest_event_type_name`,
    s.`latest_status_name`
ORDER BY
    `package_count` DESC,
    s.`latest_event_type_name`,
    s.`latest_status_name`;

SET @sql_validate_completion_flag := IF(
    @has_is_middle_mile_complete > 0,
    CONCAT(
        'SELECT ''POST_REPAIR_COMPLETION_FLAG_CHECK'' AS `report_section`, s.* ',
        'FROM `sim_package_latest_snapshot` s ',
        'WHERE s.`batch_id` = ', @target_batch_id, ' ',
        '  AND COALESCE(s.`is_middle_mile_complete`, 0) = 1 ',
        '  AND NOT (',
        '      s.`latest_facility_id` = s.`planned_destination_facility_id` ',
        '      AND s.`latest_event_type_name` = ''Sorted At Facility''',
        '  )'
    ),
    CONCAT(
        'SELECT ''POST_REPAIR_COMPLETION_FLAG_CHECK_SKIPPED'' AS `report_section`, ',
        '''sim_package_latest_snapshot.is_middle_mile_complete does not exist in this schema; using freeze-based validation only.'' AS note'
    )
);
PREPARE stmt_validate_completion_flag FROM @sql_validate_completion_flag;
EXECUTE stmt_validate_completion_flag;
DEALLOCATE PREPARE stmt_validate_completion_flag;

SELECT
    'POST_REPAIR_INVALID_PLAN_COUNTS' AS `report_section`,
    mp.`validation_error`,
    COUNT(*) AS `row_count`
FROM `sim_package_movement_plan` mp
WHERE mp.`batch_id` = @target_batch_id
  AND mp.`plan_status` = 'INVALID'
GROUP BY mp.`validation_error`
ORDER BY `row_count` DESC, mp.`validation_error`;

SELECT
    'POST_REPAIR_ELIGIBLE_PACKAGES' AS `report_section`,
    COUNT(*) AS `still_eligible_middle_mile_packages`
FROM `sim_package_latest_snapshot` s
LEFT JOIN `sim_package_freeze_plan` f
    ON f.`batch_id` = s.`batch_id`
   AND f.`package_id` = s.`package_id`
WHERE s.`batch_id` = @target_batch_id
  AND f.`package_id` IS NULL
  AND COALESCE(s.`is_final_or_excluded`, 0) = 0;

SELECT
    'POST_REPAIR_LATEST_EVENT_DISTRIBUTION' AS `report_section`,
    s.`latest_event_type_name`,
    s.`latest_status_name`,
    COUNT(*) AS `package_count`
FROM `sim_package_latest_snapshot` s
WHERE s.`batch_id` = @target_batch_id
GROUP BY s.`latest_event_type_name`, s.`latest_status_name`
ORDER BY `package_count` DESC, s.`latest_event_type_name`, s.`latest_status_name`;

-- After reviewing the diagnostics above, continue with:
-- CALL sim_RunMiddleMileLifecycleBatch(
--     1,
--     0.0001,
--     0.0000,
--     'Continuation after premature destination-freeze and staffing-rule repair'
-- );
