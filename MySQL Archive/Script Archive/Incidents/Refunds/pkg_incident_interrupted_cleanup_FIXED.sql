USE `postal_bi_system`;

DROP PROCEDURE IF EXISTS `pkg_interrupt_CleanupStageData`;
DROP PROCEDURE IF EXISTS `pkg_interrupt_ReviewFailedGeneratedPackages`;

DELIMITER $$

CREATE PROCEDURE `pkg_interrupt_CleanupStageData`(
    IN p_cleanup_mode VARCHAR(40),
    IN p_older_than_days INT
)
BEGIN
    DECLARE v_days INT DEFAULT 30;
    DECLARE v_mode VARCHAR(40) DEFAULT UPPER(COALESCE(p_cleanup_mode, 'DRY_RUN_ONLY'));

    SET v_days = CASE
        WHEN COALESCE(p_older_than_days, 0) <= 0 THEN 30
        ELSE p_older_than_days
    END;

    IF v_mode = 'DRY_RUN_ONLY' THEN
        DELETE s
        FROM `pkg_interrupt_stage` s
        JOIN `pkg_interrupt_batch` b
            ON b.`batch_id` = s.`batch_id`
        WHERE b.`dry_run_flag` = 1
          AND b.`created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;

        DELETE FROM `pkg_interrupt_batch`
        WHERE `dry_run_flag` = 1
          AND `created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;
    ELSEIF v_mode = 'COMPLETED_ONLY' THEN
        DELETE s
        FROM `pkg_interrupt_stage` s
        JOIN `pkg_interrupt_batch` b
            ON b.`batch_id` = s.`batch_id`
        WHERE b.`batch_status` IN ('COMPLETED', 'COMPLETED_WITH_ERRORS')
          AND b.`created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;

        DELETE FROM `pkg_interrupt_batch`
        WHERE `batch_status` IN ('COMPLETED', 'COMPLETED_WITH_ERRORS')
          AND `created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;
    ELSEIF v_mode = 'FAILED_METADATA_ONLY' THEN
        DELETE s
        FROM `pkg_interrupt_stage` s
        JOIN `pkg_interrupt_batch` b
            ON b.`batch_id` = s.`batch_id`
        WHERE b.`batch_status` = 'FAILED'
          AND b.`created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;

        DELETE FROM `pkg_interrupt_batch`
        WHERE `batch_status` = 'FAILED'
          AND `created_at` < CURRENT_TIMESTAMP - INTERVAL v_days DAY;
    ELSE
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'p_cleanup_mode must be DRY_RUN_ONLY, COMPLETED_ONLY, or FAILED_METADATA_ONLY.';
    END IF;
END $$

CREATE PROCEDURE `pkg_interrupt_ReviewFailedGeneratedPackages`(
    IN p_batch_id BIGINT,
    IN p_recovery_mode VARCHAR(30)
)
BEGIN
    DECLARE v_mode VARCHAR(30) DEFAULT UPPER(COALESCE(p_recovery_mode, 'REPORT_ONLY'));

    IF v_mode NOT IN ('REPORT_ONLY', 'MARK_FOR_REVIEW') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'p_recovery_mode must be REPORT_ONLY or MARK_FOR_REVIEW.';
    END IF;

    IF v_mode = 'MARK_FOR_REVIEW' THEN
        UPDATE `pkg_interrupt_stage`
        SET `review_status` = 'REQUIRES_REVIEW'
        WHERE `batch_id` = p_batch_id
          AND `stage_status` = 'FAILED'
          AND `generated_package_id` IS NOT NULL;
    END IF;

    SELECT
        s.`scenario_id`,
        HEX(s.`generated_package_id`) AS `generated_package_id`,
        s.`stage_status`,
        s.`review_status`,
        s.`service_type_name`,
        s.`package_flow_type_name`,
        s.`interruption_phase`,
        s.`generated_incident_id`,
        s.`generated_refund_id`,
        s.`generated_package_movement_id`,
        s.`incident_facility_id`,
        s.`latest_facility_id`,
        s.`incident_employee_id`,
        s.`eligible_refund_base_amount`,
        s.`failure_reason`
    FROM `pkg_interrupt_stage` s
    WHERE s.`batch_id` = p_batch_id
      AND s.`stage_status` = 'FAILED'
      AND s.`generated_package_id` IS NOT NULL
    ORDER BY s.`scenario_id`;
END $$

DELIMITER ;

/*
  Runbook

  1. Run pkg_incident_interrupted_setup_FIXED.sql
  2. Run pkg_incident_interrupted_generator_FIXED.sql
  3. Run pkg_incident_interrupted_validation_FIXED.sql
  4. Dry run first:
     CALL `pkg_incident_GenerateInterruptedPackageScenarios`(0.04, 0.03, 0.05, 0.30, 100, 1);
  5. Validate the latest batch metadata and stage distribution.
  6. Run a real batch:
     CALL `pkg_incident_GenerateInterruptedPackageScenarios`(0.04, 0.03, 0.05, 0.30, 100, 0);
  7. Validate:
     SET @pkg_interrupt_batch_id := (SELECT MAX(`batch_id`) FROM `pkg_interrupt_batch`);
     CALL `pkg_incident_ReportInterruptedScenarioBatch`(@pkg_interrupt_batch_id);
  8. Increase batch size gradually only after failures are zero or understood.
  9. Repeat real batches until refund record rate is between 3% and 5%.
*/
