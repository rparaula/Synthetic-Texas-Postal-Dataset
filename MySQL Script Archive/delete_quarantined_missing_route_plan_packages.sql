USE `postal_bi_system`;

/*
  delete_quarantined_missing_route_plan_packages.sql

  Purpose:
    - delete packages that were quarantined by the route-plan repair workflow
    - fully purge blocking child rows in the required order
    - preserve an audit trail of what was staged and deleted

  Defaults:
    - targets one repair batch at a time
    - defaults to the latest completed repair batch when @repair_batch_id is NULL
    - deletes incidents and refunds for quarantined packages

  Safety:
    - deletes only packages staged from one selected repair batch
    - does not disable foreign_key_checks
    - does not truncate production tables
    - uses one transaction around the delete phase
*/

SET @repair_batch_id := NULL;
SET @route_plan_delete_started_at := CURRENT_TIMESTAMP;
SET @route_plan_delete_batch_id := NULL;
SET @route_plan_delete_selected_repair_batch_id := NULL;
SET @route_plan_delete_prior_running_batch_count := 0;
SET @route_plan_delete_staged_package_count := 0;
SET @route_plan_delete_delete_candidate_count := 0;
SET @route_plan_delete_skip_already_deleted_count := 0;
SET @route_plan_delete_deleted_refunds_count := 0;
SET @route_plan_delete_deleted_notifications_count := 0;
SET @route_plan_delete_deleted_package_to_locker_count := 0;
SET @route_plan_delete_deleted_lockerassignment_count := 0;
SET @route_plan_delete_deleted_shippingdetails_count := 0;
SET @route_plan_delete_deleted_incidents_count := 0;
SET @route_plan_delete_deleted_packages_count := 0;
SET @route_plan_delete_remaining_delete_candidates_count := 0;
SET @route_plan_delete_missing_route_plan_count_after := 0;
SET @route_plan_delete_batch_status := 'COMPLETED';

CREATE TABLE IF NOT EXISTS `route_plan_quarantine_delete_batch` (
    `delete_batch_id` BIGINT NOT NULL AUTO_INCREMENT,
    `repair_batch_id` BIGINT NOT NULL,
    `started_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `completed_at` DATETIME DEFAULT NULL,
    `delete_batch_status` VARCHAR(40) NOT NULL,
    `staged_package_count` INT NOT NULL DEFAULT 0,
    `delete_candidate_count` INT NOT NULL DEFAULT 0,
    `skipped_package_count` INT NOT NULL DEFAULT 0,
    `deleted_refunds_count` INT NOT NULL DEFAULT 0,
    `deleted_notifications_count` INT NOT NULL DEFAULT 0,
    `deleted_package_to_locker_count` INT NOT NULL DEFAULT 0,
    `deleted_lockerassignment_count` INT NOT NULL DEFAULT 0,
    `deleted_shippingdetails_count` INT NOT NULL DEFAULT 0,
    `deleted_incidents_count` INT NOT NULL DEFAULT 0,
    `deleted_package_count` INT NOT NULL DEFAULT 0,
    `remaining_delete_candidate_count` INT NOT NULL DEFAULT 0,
    `missing_route_plan_count_after` INT NOT NULL DEFAULT 0,
    `notes` VARCHAR(500) DEFAULT NULL,
    PRIMARY KEY (`delete_batch_id`),
    KEY `idx_route_plan_quarantine_delete_batch_status` (`delete_batch_status`, `started_at`),
    KEY `idx_route_plan_quarantine_delete_batch_repair_batch` (`repair_batch_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `route_plan_quarantine_delete_stage` (
    `delete_batch_id` BIGINT NOT NULL,
    `repair_batch_id` BIGINT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `repair_reason` VARCHAR(50) DEFAULT NULL,
    `package_flow_type_name` VARCHAR(30) DEFAULT NULL,
    `service_type_name` VARCHAR(30) DEFAULT NULL,
    `incident_count` INT NOT NULL DEFAULT 0,
    `refund_count` INT NOT NULL DEFAULT 0,
    `notification_count` INT NOT NULL DEFAULT 0,
    `shippingdetails_exists_flag` TINYINT(1) NOT NULL DEFAULT 0,
    `package_to_locker_exists_flag` TINYINT(1) NOT NULL DEFAULT 0,
    `locker_assignment_id` INT DEFAULT NULL,
    `package_exists_before_delete` TINYINT(1) NOT NULL DEFAULT 0,
    `delete_action` VARCHAR(30) NOT NULL DEFAULT 'DELETE_PACKAGE',
    `package_exists_after_delete` TINYINT(1) NOT NULL DEFAULT 1,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`delete_batch_id`, `package_id`),
    KEY `idx_route_plan_quarantine_delete_stage_action` (`delete_batch_id`, `delete_action`),
    KEY `idx_route_plan_quarantine_delete_stage_repair_batch` (`repair_batch_id`),
    KEY `idx_route_plan_quarantine_delete_stage_locker_assignment` (`locker_assignment_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

SELECT COUNT(*)
INTO @route_plan_delete_prior_running_batch_count
FROM `route_plan_quarantine_delete_batch`
WHERE `delete_batch_status` = 'RUNNING'
  AND `completed_at` IS NULL;

SET @route_plan_delete_selected_repair_batch_id := COALESCE(
    @repair_batch_id,
    (
        SELECT MAX(rpb.`repair_batch_id`)
        FROM `route_plan_repair_batch` rpb
        WHERE rpb.`batch_status` IN ('COMPLETED', 'COMPLETED_WITH_WARNINGS')
    )
);

INSERT INTO `route_plan_quarantine_delete_batch` (
    `repair_batch_id`,
    `started_at`,
    `delete_batch_status`,
    `notes`
)
VALUES (
    @route_plan_delete_selected_repair_batch_id,
    @route_plan_delete_started_at,
    'RUNNING',
    'Deletes quarantined packages from one route-plan repair batch.'
);

SET @route_plan_delete_batch_id := LAST_INSERT_ID();

DELETE FROM `route_plan_quarantine_delete_stage`
WHERE `delete_batch_id` = @route_plan_delete_batch_id;

INSERT INTO `route_plan_quarantine_delete_stage` (
    `delete_batch_id`,
    `repair_batch_id`,
    `package_id`,
    `repair_reason`,
    `package_flow_type_name`,
    `service_type_name`,
    `incident_count`,
    `refund_count`,
    `notification_count`,
    `shippingdetails_exists_flag`,
    `package_to_locker_exists_flag`,
    `locker_assignment_id`,
    `package_exists_before_delete`,
    `delete_action`,
    `package_exists_after_delete`
)
SELECT
    @route_plan_delete_batch_id,
    s.`repair_batch_id`,
    s.`package_id`,
    s.`repair_reason`,
    s.`package_flow_type_name`,
    s.`service_type_name`,
    COALESCE(inc.`incident_count`, 0),
    COALESCE(ref.`refund_count`, 0),
    COALESCE(notif.`notification_count`, 0),
    CASE WHEN sd.`package_id` IS NULL THEN 0 ELSE 1 END,
    CASE WHEN ptl.`package_id` IS NULL THEN 0 ELSE 1 END,
    ptl.`locker_assignment_id`,
    CASE WHEN p.`package_id` IS NULL THEN 0 ELSE 1 END,
    CASE
        WHEN p.`package_id` IS NULL THEN 'SKIP_ALREADY_DELETED'
        ELSE 'DELETE_PACKAGE'
    END,
    CASE WHEN p.`package_id` IS NULL THEN 0 ELSE 1 END
FROM `route_plan_repair_stage` s
LEFT JOIN `package` p
    ON p.`package_id` = s.`package_id`
LEFT JOIN (
    SELECT
        i.`package_id`,
        COUNT(*) AS `incident_count`
    FROM `incident` i
    WHERE i.`package_id` IS NOT NULL
    GROUP BY i.`package_id`
) inc
    ON inc.`package_id` = s.`package_id`
LEFT JOIN (
    SELECT
        r.`package_id`,
        COUNT(*) AS `refund_count`
    FROM `refunds` r
    GROUP BY r.`package_id`
) ref
    ON ref.`package_id` = s.`package_id`
LEFT JOIN (
    SELECT
        n.`package_id`,
        COUNT(*) AS `notification_count`
    FROM `notifications` n
    GROUP BY n.`package_id`
) notif
    ON notif.`package_id` = s.`package_id`
LEFT JOIN `shippingdetails` sd
    ON sd.`package_id` = s.`package_id`
LEFT JOIN `package_to_locker` ptl
    ON ptl.`package_id` = s.`package_id`
WHERE s.`repair_batch_id` = @route_plan_delete_selected_repair_batch_id
  AND s.`repair_action` = 'QUARANTINE';

SELECT COUNT(*)
INTO @route_plan_delete_staged_package_count
FROM `route_plan_quarantine_delete_stage`
WHERE `delete_batch_id` = @route_plan_delete_batch_id;

SELECT COUNT(*)
INTO @route_plan_delete_delete_candidate_count
FROM `route_plan_quarantine_delete_stage`
WHERE `delete_batch_id` = @route_plan_delete_batch_id
  AND `delete_action` = 'DELETE_PACKAGE';

SELECT COUNT(*)
INTO @route_plan_delete_skip_already_deleted_count
FROM `route_plan_quarantine_delete_stage`
WHERE `delete_batch_id` = @route_plan_delete_batch_id
  AND `delete_action` = 'SKIP_ALREADY_DELETED';

/* ---------------------------------------------------------------------- */
/* Precheck reports                                                        */
/* ---------------------------------------------------------------------- */

SELECT
    @route_plan_delete_batch_id AS `delete_batch_id`,
    @route_plan_delete_selected_repair_batch_id AS `repair_batch_id`,
    @route_plan_delete_prior_running_batch_count AS `prior_running_delete_batch_count`,
    @route_plan_delete_staged_package_count AS `staged_package_count`,
    @route_plan_delete_delete_candidate_count AS `delete_candidate_count`,
    @route_plan_delete_skip_already_deleted_count AS `skip_already_deleted_count`;

SELECT
    `delete_action`,
    COUNT(*) AS `package_count`
FROM `route_plan_quarantine_delete_stage`
WHERE `delete_batch_id` = @route_plan_delete_batch_id
GROUP BY `delete_action`
ORDER BY `delete_action`;

SELECT
    SUM(`refund_count`) AS `refund_rows_to_delete`,
    SUM(`notification_count`) AS `notification_rows_to_delete`,
    SUM(`shippingdetails_exists_flag`) AS `shippingdetails_rows_to_delete`,
    SUM(`package_to_locker_exists_flag`) AS `package_to_locker_rows_to_delete`,
    COUNT(DISTINCT CASE WHEN `locker_assignment_id` IS NOT NULL THEN `locker_assignment_id` END) AS `lockerassignment_rows_to_delete`,
    SUM(`incident_count`) AS `incident_rows_to_delete`
FROM `route_plan_quarantine_delete_stage`
WHERE `delete_batch_id` = @route_plan_delete_batch_id
  AND `delete_action` = 'DELETE_PACKAGE';

SELECT
    HEX(`package_id`) AS `package_id_hex`,
    `repair_reason`,
    `package_flow_type_name`,
    `service_type_name`,
    `incident_count`,
    `refund_count`,
    `notification_count`,
    `shippingdetails_exists_flag`,
    `package_to_locker_exists_flag`,
    `locker_assignment_id`,
    `delete_action`
FROM `route_plan_quarantine_delete_stage`
WHERE `delete_batch_id` = @route_plan_delete_batch_id
ORDER BY `delete_action`, `repair_reason`, `package_id_hex`;

START TRANSACTION;

DELETE r
FROM `refunds` r
JOIN `route_plan_quarantine_delete_stage` s
    ON s.`package_id` = r.`package_id`
WHERE s.`delete_batch_id` = @route_plan_delete_batch_id
  AND s.`delete_action` = 'DELETE_PACKAGE';

SET @route_plan_delete_deleted_refunds_count := ROW_COUNT();

DELETE n
FROM `notifications` n
JOIN `route_plan_quarantine_delete_stage` s
    ON s.`package_id` = n.`package_id`
WHERE s.`delete_batch_id` = @route_plan_delete_batch_id
  AND s.`delete_action` = 'DELETE_PACKAGE';

SET @route_plan_delete_deleted_notifications_count := ROW_COUNT();

DELETE ptl
FROM `package_to_locker` ptl
JOIN `route_plan_quarantine_delete_stage` s
    ON s.`package_id` = ptl.`package_id`
WHERE s.`delete_batch_id` = @route_plan_delete_batch_id
  AND s.`delete_action` = 'DELETE_PACKAGE';

SET @route_plan_delete_deleted_package_to_locker_count := ROW_COUNT();

DELETE la
FROM `lockerassignment` la
JOIN `route_plan_quarantine_delete_stage` s
    ON s.`locker_assignment_id` = la.`locker_assignment_id`
WHERE s.`delete_batch_id` = @route_plan_delete_batch_id
  AND s.`delete_action` = 'DELETE_PACKAGE'
  AND s.`locker_assignment_id` IS NOT NULL;

SET @route_plan_delete_deleted_lockerassignment_count := ROW_COUNT();

DELETE sd
FROM `shippingdetails` sd
JOIN `route_plan_quarantine_delete_stage` s
    ON s.`package_id` = sd.`package_id`
WHERE s.`delete_batch_id` = @route_plan_delete_batch_id
  AND s.`delete_action` = 'DELETE_PACKAGE';

SET @route_plan_delete_deleted_shippingdetails_count := ROW_COUNT();

DELETE i
FROM `incident` i
JOIN `route_plan_quarantine_delete_stage` s
    ON s.`package_id` = i.`package_id`
WHERE s.`delete_batch_id` = @route_plan_delete_batch_id
  AND s.`delete_action` = 'DELETE_PACKAGE';

SET @route_plan_delete_deleted_incidents_count := ROW_COUNT();

DELETE p
FROM `package` p
JOIN `route_plan_quarantine_delete_stage` s
    ON s.`package_id` = p.`package_id`
WHERE s.`delete_batch_id` = @route_plan_delete_batch_id
  AND s.`delete_action` = 'DELETE_PACKAGE';

SET @route_plan_delete_deleted_packages_count := ROW_COUNT();

UPDATE `route_plan_quarantine_delete_stage` s
LEFT JOIN `package` p
    ON p.`package_id` = s.`package_id`
SET
    s.`package_exists_after_delete` = CASE
        WHEN p.`package_id` IS NULL THEN 0
        ELSE 1
    END
WHERE s.`delete_batch_id` = @route_plan_delete_batch_id;

SELECT COUNT(*)
INTO @route_plan_delete_remaining_delete_candidates_count
FROM `route_plan_quarantine_delete_stage`
WHERE `delete_batch_id` = @route_plan_delete_batch_id
  AND `delete_action` = 'DELETE_PACKAGE'
  AND `package_exists_after_delete` = 1;

SELECT COUNT(*)
INTO @route_plan_delete_missing_route_plan_count_after
FROM `package` p
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = p.`package_id`
WHERE prp.`package_id` IS NULL;

SET @route_plan_delete_batch_status := CASE
    WHEN @route_plan_delete_prior_running_batch_count > 0 THEN 'COMPLETED_WITH_WARNINGS'
    WHEN @route_plan_delete_remaining_delete_candidates_count > 0 THEN 'COMPLETED_WITH_WARNINGS'
    ELSE 'COMPLETED'
END;

UPDATE `route_plan_quarantine_delete_batch`
SET
    `completed_at` = CURRENT_TIMESTAMP,
    `delete_batch_status` = @route_plan_delete_batch_status,
    `staged_package_count` = @route_plan_delete_staged_package_count,
    `delete_candidate_count` = @route_plan_delete_delete_candidate_count,
    `skipped_package_count` = @route_plan_delete_skip_already_deleted_count,
    `deleted_refunds_count` = @route_plan_delete_deleted_refunds_count,
    `deleted_notifications_count` = @route_plan_delete_deleted_notifications_count,
    `deleted_package_to_locker_count` = @route_plan_delete_deleted_package_to_locker_count,
    `deleted_lockerassignment_count` = @route_plan_delete_deleted_lockerassignment_count,
    `deleted_shippingdetails_count` = @route_plan_delete_deleted_shippingdetails_count,
    `deleted_incidents_count` = @route_plan_delete_deleted_incidents_count,
    `deleted_package_count` = @route_plan_delete_deleted_packages_count,
    `remaining_delete_candidate_count` = @route_plan_delete_remaining_delete_candidates_count,
    `missing_route_plan_count_after` = @route_plan_delete_missing_route_plan_count_after
WHERE `delete_batch_id` = @route_plan_delete_batch_id;

COMMIT;

/* ---------------------------------------------------------------------- */
/* Final reports                                                           */
/* ---------------------------------------------------------------------- */

SELECT
    @route_plan_delete_batch_id AS `delete_batch_id`,
    @route_plan_delete_selected_repair_batch_id AS `repair_batch_id`,
    @route_plan_delete_batch_status AS `delete_batch_status`,
    @route_plan_delete_staged_package_count AS `staged_package_count`,
    @route_plan_delete_delete_candidate_count AS `delete_candidate_count`,
    @route_plan_delete_skip_already_deleted_count AS `skip_already_deleted_count`,
    @route_plan_delete_deleted_refunds_count AS `deleted_refunds_count`,
    @route_plan_delete_deleted_notifications_count AS `deleted_notifications_count`,
    @route_plan_delete_deleted_package_to_locker_count AS `deleted_package_to_locker_count`,
    @route_plan_delete_deleted_lockerassignment_count AS `deleted_lockerassignment_count`,
    @route_plan_delete_deleted_shippingdetails_count AS `deleted_shippingdetails_count`,
    @route_plan_delete_deleted_incidents_count AS `deleted_incidents_count`,
    @route_plan_delete_deleted_packages_count AS `deleted_package_count`,
    @route_plan_delete_remaining_delete_candidates_count AS `remaining_delete_candidate_count`,
    @route_plan_delete_missing_route_plan_count_after AS `missing_route_plan_count_after`;

SELECT
    `delete_batch_id`,
    `repair_batch_id`,
    `started_at`,
    `delete_batch_status`,
    `staged_package_count`,
    `delete_candidate_count`,
    `skipped_package_count`,
    `deleted_package_count`,
    `remaining_delete_candidate_count`
FROM `route_plan_quarantine_delete_batch`
WHERE `delete_batch_status` = 'RUNNING'
  AND `completed_at` IS NULL
ORDER BY `started_at`;

SELECT
    `delete_action`,
    `package_exists_before_delete`,
    `package_exists_after_delete`,
    COUNT(*) AS `package_count`
FROM `route_plan_quarantine_delete_stage`
WHERE `delete_batch_id` = @route_plan_delete_batch_id
GROUP BY `delete_action`, `package_exists_before_delete`, `package_exists_after_delete`
ORDER BY `delete_action`, `package_exists_before_delete`, `package_exists_after_delete`;

SELECT
    HEX(`package_id`) AS `package_id_hex`,
    `repair_reason`,
    `package_flow_type_name`,
    `service_type_name`,
    `delete_action`,
    `package_exists_before_delete`,
    `package_exists_after_delete`
FROM `route_plan_quarantine_delete_stage`
WHERE `delete_batch_id` = @route_plan_delete_batch_id
ORDER BY `delete_action`, `repair_reason`, `package_id_hex`;

SELECT
    COUNT(*) AS `remaining_staged_delete_packages_still_in_package`
FROM `route_plan_quarantine_delete_stage` s
JOIN `package` p
    ON p.`package_id` = s.`package_id`
WHERE s.`delete_batch_id` = @route_plan_delete_batch_id
  AND s.`delete_action` = 'DELETE_PACKAGE';

SELECT
    COUNT(*) AS `remaining_package_to_locker_rows_for_deleted_packages`
FROM `route_plan_quarantine_delete_stage` s
JOIN `package_to_locker` ptl
    ON ptl.`package_id` = s.`package_id`
WHERE s.`delete_batch_id` = @route_plan_delete_batch_id
  AND s.`delete_action` = 'DELETE_PACKAGE';

SELECT
    COUNT(*) AS `remaining_linked_lockerassignment_rows_for_deleted_packages`
FROM `route_plan_quarantine_delete_stage` s
JOIN `lockerassignment` la
    ON la.`locker_assignment_id` = s.`locker_assignment_id`
WHERE s.`delete_batch_id` = @route_plan_delete_batch_id
  AND s.`delete_action` = 'DELETE_PACKAGE'
  AND s.`locker_assignment_id` IS NOT NULL;

SELECT
    COUNT(*) AS `missing_route_plan_count_after_repair_and_delete`
FROM `package` p
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = p.`package_id`
WHERE prp.`package_id` IS NULL;
