/*
  Short-term repair for invalid local P2P "Sent To Facility" rows.

  Purpose:
    - identify invalid P2P middle-mile departure rows where the package is
      already at a destination-side Post Office
    - archive those package_movement rows into a permanent audit table
    - abort if any safety checks fail
    - delete only the invalid package_movement rows
    - reset affected packages to package_status = 'Processing'

  Safety notes:
    - set-based only; no cursors, loops, or per-row procedure calls
    - does not modify shippingdetails, customer, territory, route plan,
      facility geography, or destination data
    - does not invent a new destination facility
    - does not set to_facility_id = from_facility_id
    - does not delete package rows
    - aborts with SIGNAL SQLSTATE '45000' if expected safeguards fail
    - package_movement has an AFTER DELETE trigger that recalculates
      transportation cost; this script leaves that trigger active

  Rollback strategy:
    - this script guarantees audit-before-delete
    - restoring deleted package_movement rows would require a manual
      reinsertion workflow using repair_bad_local_p2p_sent_audit
*/

SET @old_sql_safe_updates = @@SQL_SAFE_UPDATES;
SET SQL_SAFE_UPDATES = 0;

CREATE TABLE IF NOT EXISTS `repair_bad_local_p2p_sent_audit` (
    `repair_audit_id` BIGINT NOT NULL AUTO_INCREMENT,
    `package_movement_id` INT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `facility_id` INT DEFAULT NULL,
    `from_facility_id` INT DEFAULT NULL,
    `to_facility_id` INT DEFAULT NULL,
    `package_movement_event_type_id` INT NOT NULL,
    `event_timestamp` DATETIME NOT NULL,
    `original_package_status_id` INT NOT NULL,
    `repair_reason` VARCHAR(255) NOT NULL,
    `archived_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`repair_audit_id`),
    UNIQUE KEY `ux_repair_bad_local_p2p_sent_audit_movement` (`package_movement_id`),
    KEY `ix_repair_bad_local_p2p_sent_audit_package` (`package_id`),
    KEY `ix_repair_bad_local_p2p_sent_audit_archived_at` (`archived_at`)
) ENGINE=InnoDB;

DROP PROCEDURE IF EXISTS `repair_bad_local_p2p_sent_rows`;

DELIMITER $$

CREATE PROCEDURE `repair_bad_local_p2p_sent_rows`()
BEGIN
    DECLARE v_processing_status_id INT DEFAULT NULL;
    DECLARE v_processing_status_count INT DEFAULT 0;
    DECLARE v_stage_row_count INT DEFAULT 0;
    DECLARE v_distinct_package_count INT DEFAULT 0;
    DECLARE v_incident_count INT DEFAULT 0;
    DECLARE v_refund_count INT DEFAULT 0;
    DECLARE v_later_movement_count INT DEFAULT 0;
    DECLARE v_deleted_count INT DEFAULT 0;
    DECLARE v_updated_package_count INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    DROP TEMPORARY TABLE IF EXISTS `tmp_bad_local_p2p_sent_rows`;

    CREATE TEMPORARY TABLE `tmp_bad_local_p2p_sent_rows` (
        `package_movement_id` INT NOT NULL,
        `package_id` BINARY(16) NOT NULL,
        `facility_id` INT DEFAULT NULL,
        `from_facility_id` INT DEFAULT NULL,
        `to_facility_id` INT DEFAULT NULL,
        `package_movement_event_type_id` INT NOT NULL,
        `event_timestamp` DATETIME NOT NULL,
        `original_package_status_id` INT NOT NULL,
        `package_flow_type_name` VARCHAR(30) NOT NULL,
        `from_facility_type_name` VARCHAR(80) DEFAULT NULL,
        `event_type_name` VARCHAR(80) NOT NULL,
        PRIMARY KEY (`package_movement_id`),
        KEY `ix_tmp_bad_local_p2p_sent_rows_package_time` (`package_id`, `event_timestamp`)
    ) ENGINE=InnoDB;

    INSERT INTO `tmp_bad_local_p2p_sent_rows` (
        `package_movement_id`,
        `package_id`,
        `facility_id`,
        `from_facility_id`,
        `to_facility_id`,
        `package_movement_event_type_id`,
        `event_timestamp`,
        `original_package_status_id`,
        `package_flow_type_name`,
        `from_facility_type_name`,
        `event_type_name`
    )
    SELECT
        pm.`package_movement_id`,
        pm.`package_id`,
        pm.`facility_id`,
        pm.`from_facility_id`,
        pm.`to_facility_id`,
        pm.`package_movement_event_type_id`,
        pm.`event_timestamp`,
        pm.`package_status_id`,
        pft.`package_flow_type_name`,
        fft.`facility_type_name` AS from_facility_type_name,
        met.`event_type_name`
    FROM `package_movement` pm
    JOIN `package` p
        ON p.`package_id` = pm.`package_id`
    JOIN `package_flow_type` pft
        ON pft.`package_flow_type_id` = p.`package_flow_type_id`
    JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
    LEFT JOIN `facility` ff
        ON ff.`facility_id` = pm.`from_facility_id`
    LEFT JOIN `facility_type` fft
        ON fft.`facility_type_id` = ff.`facility_type_id`
    WHERE pm.`to_facility_id` IS NULL
      AND pm.`from_facility_id` IS NOT NULL
      AND pft.`package_flow_type_name` = 'P2P'
      AND met.`event_type_name` = 'Sent To Facility'
      AND fft.`facility_type_name` = 'Post Office';

    SELECT
        COUNT(*)
    INTO v_stage_row_count
    FROM `tmp_bad_local_p2p_sent_rows`;

    SELECT
        COUNT(DISTINCT `package_id`)
    INTO v_distinct_package_count
    FROM `tmp_bad_local_p2p_sent_rows`;

    SELECT
        COUNT(*)
    INTO v_incident_count
    FROM `incident` i
    JOIN `tmp_bad_local_p2p_sent_rows` t
        ON t.`package_movement_id` = i.`package_movement_id`;

    SELECT
        COUNT(*)
    INTO v_refund_count
    FROM `refunds` r
    JOIN `incident` i
        ON i.`incident_id` = r.`incident_id`
    JOIN `tmp_bad_local_p2p_sent_rows` t
        ON t.`package_movement_id` = i.`package_movement_id`;

    SELECT
        COUNT(*)
    INTO v_later_movement_count
    FROM `tmp_bad_local_p2p_sent_rows` t
    JOIN `package_movement` pm_later
        ON pm_later.`package_id` = t.`package_id`
       AND (
            pm_later.`event_timestamp` > t.`event_timestamp`
            OR (
                pm_later.`event_timestamp` = t.`event_timestamp`
                AND pm_later.`package_movement_id` > t.`package_movement_id`
            )
       );

    SELECT
        COUNT(*),
        MAX(`package_status_id`)
    INTO
        v_processing_status_count,
        v_processing_status_id
    FROM `package_status`
    WHERE `status_name` = 'Processing';

    /* Pre-repair validation output */
    SELECT
        v_stage_row_count AS staged_bad_row_count,
        v_distinct_package_count AS distinct_affected_package_count,
        v_incident_count AS incident_count_on_staged_rows,
        v_refund_count AS refund_count_on_staged_incidents,
        v_later_movement_count AS later_movement_count,
        v_processing_status_count AS processing_status_lookup_count,
        v_processing_status_id AS processing_status_id;

    SELECT
        `package_flow_type_name`,
        COALESCE(`from_facility_type_name`, 'UNKNOWN') AS from_facility_type_name,
        `event_type_name`,
        COUNT(*) AS row_count
    FROM `tmp_bad_local_p2p_sent_rows`
    GROUP BY
        `package_flow_type_name`,
        COALESCE(`from_facility_type_name`, 'UNKNOWN'),
        `event_type_name`
    ORDER BY
        `package_flow_type_name`,
        from_facility_type_name,
        `event_type_name`;

    SELECT
        t.`package_movement_id`,
        HEX(t.`package_id`) AS package_id_hex,
        t.`facility_id`,
        t.`from_facility_id`,
        t.`to_facility_id`,
        t.`event_timestamp`,
        t.`original_package_status_id`
    FROM `tmp_bad_local_p2p_sent_rows` t
    ORDER BY t.`package_movement_id`;

    IF v_stage_row_count = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Repair aborted: no invalid local P2P Sent To Facility rows were staged.';
    END IF;

    IF v_stage_row_count > 33 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Repair aborted: staged row count exceeded the expected maximum of 33.';
    END IF;

    IF v_processing_status_count <> 1 OR v_processing_status_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Repair aborted: package_status ''Processing'' could not be resolved uniquely.';
    END IF;

    IF v_incident_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Repair aborted: one or more staged package_movement rows are referenced by incident records.';
    END IF;

    IF v_refund_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Repair aborted: one or more staged package_movement rows are referenced by refund-linked incidents.';
    END IF;

    IF v_later_movement_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Repair aborted: one or more staged packages have later package_movement rows after the invalid movement.';
    END IF;

    INSERT IGNORE INTO `repair_bad_local_p2p_sent_audit` (
        `package_movement_id`,
        `package_id`,
        `facility_id`,
        `from_facility_id`,
        `to_facility_id`,
        `package_movement_event_type_id`,
        `event_timestamp`,
        `original_package_status_id`,
        `repair_reason`
    )
    SELECT
        t.`package_movement_id`,
        t.`package_id`,
        t.`facility_id`,
        t.`from_facility_id`,
        t.`to_facility_id`,
        t.`package_movement_event_type_id`,
        t.`event_timestamp`,
        t.`original_package_status_id`,
        'Invalid local P2P middle-mile Sent To Facility row removed because package was already at a destination-side Post Office.'
    FROM `tmp_bad_local_p2p_sent_rows` t;

    START TRANSACTION;

    DELETE pm
    FROM `package_movement` pm
    JOIN `tmp_bad_local_p2p_sent_rows` t
        ON t.`package_movement_id` = pm.`package_movement_id`;

    SET v_deleted_count = ROW_COUNT();

    UPDATE `package` p
    JOIN (
        SELECT DISTINCT `package_id`
        FROM `tmp_bad_local_p2p_sent_rows`
    ) affected
        ON affected.`package_id` = p.`package_id`
    SET p.`package_status_id` = v_processing_status_id;

    SET v_updated_package_count = ROW_COUNT();

    COMMIT;

    /* Post-repair validation output */
    SELECT
        v_deleted_count AS deleted_package_movement_row_count,
        v_updated_package_count AS updated_package_row_count;

    SELECT
        COUNT(*) AS remaining_invalid_row_count
    FROM `package_movement` pm
    JOIN `package` p
        ON p.`package_id` = pm.`package_id`
    JOIN `package_flow_type` pft
        ON pft.`package_flow_type_id` = p.`package_flow_type_id`
    JOIN `package_movement_event_type` met
        ON met.`package_movement_event_type_id` = pm.`package_movement_event_type_id`
    LEFT JOIN `facility` ff
        ON ff.`facility_id` = pm.`from_facility_id`
    LEFT JOIN `facility_type` fft
        ON fft.`facility_type_id` = ff.`facility_type_id`
    WHERE pm.`to_facility_id` IS NULL
      AND pm.`from_facility_id` IS NOT NULL
      AND pft.`package_flow_type_name` = 'P2P'
      AND met.`event_type_name` = 'Sent To Facility'
      AND fft.`facility_type_name` = 'Post Office';

    SELECT
        COUNT(*) AS deleted_movement_ids_still_present_count
    FROM `package_movement` pm
    JOIN `tmp_bad_local_p2p_sent_rows` t
        ON t.`package_movement_id` = pm.`package_movement_id`;

    SELECT
        HEX(p.`package_id`) AS package_id_hex,
        ps.`package_status_id`,
        ps.`status_name`
    FROM `package` p
    JOIN (
        SELECT DISTINCT `package_id`
        FROM `tmp_bad_local_p2p_sent_rows`
    ) affected
        ON affected.`package_id` = p.`package_id`
    JOIN `package_status` ps
        ON ps.`package_status_id` = p.`package_status_id`
    ORDER BY package_id_hex;

    SELECT
        COUNT(*) AS audit_row_count_for_staged_rows
    FROM `repair_bad_local_p2p_sent_audit` a
    JOIN `tmp_bad_local_p2p_sent_rows` t
        ON t.`package_movement_id` = a.`package_movement_id`;
END $$

DELIMITER ;

CALL `repair_bad_local_p2p_sent_rows`();
DROP PROCEDURE IF EXISTS `repair_bad_local_p2p_sent_rows`;

SET SQL_SAFE_UPDATES = @old_sql_safe_updates;
