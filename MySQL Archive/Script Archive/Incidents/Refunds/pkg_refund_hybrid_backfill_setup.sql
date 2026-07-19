USE `postal_bi_system`;

/*
  Hybrid incident refund backfill staging setup.

  Safe scope:
    - drops and recreates staging-only metadata objects for the hybrid refund backfill
    - does not alter production OLTP tables such as incident, package, package_movement, shipping_cost, or refunds
*/

DROP TABLE IF EXISTS `refund_hybrid_backfill_stage`;
DROP TABLE IF EXISTS `refund_hybrid_backfill_batch`;

CREATE TABLE `refund_hybrid_backfill_batch` (
    `backfill_batch_id` BIGINT NOT NULL AUTO_INCREMENT,
    `batch_uuid` CHAR(36) NOT NULL,
    `requested_refund_count` INT NOT NULL,
    `requested_batch_size` INT NOT NULL,
    `planned_stage_count` INT NOT NULL DEFAULT 0,
    `planned_refund_count` INT NOT NULL DEFAULT 0,
    `applied_refund_count` INT NOT NULL DEFAULT 0,
    `skipped_count` INT NOT NULL DEFAULT 0,
    `failed_count` INT NOT NULL DEFAULT 0,
    `dry_run_flag` TINYINT(1) NOT NULL DEFAULT 1,
    `batch_status` VARCHAR(40) NOT NULL DEFAULT 'PLANNING',
    `current_total_incidents_before` BIGINT NOT NULL DEFAULT 0,
    `current_total_refunds_before` BIGINT NOT NULL DEFAULT 0,
    `current_total_candidates_before` BIGINT NOT NULL DEFAULT 0,
    `current_total_incidents_after` BIGINT DEFAULT NULL,
    `current_total_refunds_after` BIGINT DEFAULT NULL,
    `started_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `completed_at` DATETIME DEFAULT NULL,
    `summary_message` VARCHAR(1000) DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`backfill_batch_id`),
    UNIQUE KEY `uq_refund_hybrid_backfill_batch_uuid` (`batch_uuid`),
    KEY `idx_refund_hybrid_backfill_batch_status` (`batch_status`, `created_at`),
    KEY `idx_refund_hybrid_backfill_batch_dry_run` (`dry_run_flag`, `created_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE `refund_hybrid_backfill_stage` (
    `stage_id` BIGINT NOT NULL AUTO_INCREMENT,
    `backfill_batch_id` BIGINT NOT NULL,
    `stage_sequence` INT NOT NULL,
    `deterministic_seed` BIGINT UNSIGNED NOT NULL,
    `incident_id` INT NOT NULL,
    `package_id` BINARY(16) NOT NULL,
    `package_movement_id` INT NOT NULL,
    `customer_id` BINARY(16) NOT NULL,
    `old_incident_type_id` INT NOT NULL,
    `old_incident_status_id` INT NOT NULL,
    `new_incident_status_id` INT DEFAULT NULL,
    `old_incident_severity_id` INT NOT NULL,
    `new_incident_severity_id` INT DEFAULT NULL,
    `old_package_status_id` INT NOT NULL,
    `new_package_status_id` INT DEFAULT NULL,
    `old_incident_type_name` VARCHAR(50) NOT NULL,
    `old_incident_status_name` VARCHAR(30) NOT NULL,
    `new_incident_status_name` VARCHAR(30) DEFAULT NULL,
    `old_incident_severity_name` VARCHAR(30) NOT NULL,
    `new_incident_severity_name` VARCHAR(30) DEFAULT NULL,
    `old_package_status_name` VARCHAR(30) NOT NULL,
    `new_package_status_name` VARCHAR(30) DEFAULT NULL,
    `eligibility_path` VARCHAR(50) NOT NULL DEFAULT 'SKIPPED_NO_SAFE_PATH',
    `should_create_refund` TINYINT(1) NOT NULL DEFAULT 0,
    `source_actual_shipping_charge` DECIMAL(8,2) DEFAULT NULL,
    `refund_amount` DECIMAL(8,2) DEFAULT NULL,
    `selected_refund_status` VARCHAR(15) DEFAULT NULL,
    `selected_refund_reason` VARCHAR(50) DEFAULT NULL,
    `generated_refund_id` INT DEFAULT NULL,
    `stage_status` VARCHAR(40) NOT NULL DEFAULT 'PLANNED',
    `failure_reason` VARCHAR(1000) DEFAULT NULL,
    `created_at` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`stage_id`),
    UNIQUE KEY `uq_refund_hybrid_backfill_stage_batch_sequence` (`backfill_batch_id`, `stage_sequence`),
    KEY `idx_refund_hybrid_stage_batch_status` (`backfill_batch_id`, `stage_status`),
    KEY `idx_refund_hybrid_stage_batch_path` (`backfill_batch_id`, `eligibility_path`),
    KEY `idx_refund_hybrid_stage_batch_should_refund` (`backfill_batch_id`, `should_create_refund`),
    KEY `idx_refund_hybrid_stage_incident` (`incident_id`),
    KEY `idx_refund_hybrid_stage_package` (`package_id`),
    KEY `idx_refund_hybrid_stage_generated_refund` (`generated_refund_id`),
    CONSTRAINT `fk_refund_hybrid_stage_batch`
        FOREIGN KEY (`backfill_batch_id`) REFERENCES `refund_hybrid_backfill_batch` (`backfill_batch_id`)
        ON DELETE CASCADE ON UPDATE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

/*
  Diagnostics

  Confirm current lookup values before first run.
*/

SELECT
    `package_status_id`,
    `status_name`,
    `is_final_status`
FROM `package_status`
WHERE `is_final_status` = 1
ORDER BY `package_status_id`;

SELECT
    `incident_status_id`,
    `status_name`,
    `is_closed_status`
FROM `incident_status`
ORDER BY `incident_status_id`;

SELECT
    `incident_severity_id`,
    `severity_name`
FROM `incident_severity`
ORDER BY `incident_severity_id`;

SELECT
    `incident_type_id`,
    `type_name`
FROM `incident_type`
ORDER BY `incident_type_id`;

SELECT
    `COLUMN_TYPE` AS `refund_status_enum`
FROM `information_schema`.`COLUMNS`
WHERE `TABLE_SCHEMA` = DATABASE()
  AND `TABLE_NAME` = 'refunds'
  AND `COLUMN_NAME` = 'refund_status';
