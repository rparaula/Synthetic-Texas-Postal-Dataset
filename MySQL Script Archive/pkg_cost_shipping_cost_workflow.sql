USE `postal_bi_system`;

/*
Refactor shipping_cost into a procedure-driven workflow.

This script:
  - Replaces the current shipping_cost component-cost triggers with lightweight
    nonnegative validation triggers.
  - Creates the pkg_cost_ procedure group for material, distance,
    transportation, and charge calculation.
  - Leaves the shipping_cost table definition unchanged.
  - Intentionally omits an AFTER INSERT trigger on shippingdetails because
    pkg_cost_UpsertShippingCost is intentionally strict and should be called
    explicitly after package, shippingdetails, and route plan data all exist.
*/

DELIMITER $$

/*
Drop existing cost procedures first so the script is idempotent.
*/
DROP PROCEDURE IF EXISTS `pkg_cost_RecalculateShippingCost` $$
DROP PROCEDURE IF EXISTS `pkg_cost_UpsertShippingCost` $$
DROP PROCEDURE IF EXISTS `pkg_cost_CalculateActualShippingCharge` $$
DROP PROCEDURE IF EXISTS `pkg_cost_CalculateTransportationCost` $$
DROP PROCEDURE IF EXISTS `pkg_cost_GetDistanceMilesForPackage` $$
DROP PROCEDURE IF EXISTS `pkg_cost_CalculateMaterialCost` $$

/*
Drop the old shipping_cost triggers that auto-derived component costs.
*/
DROP TRIGGER IF EXISTS `trg_shipping_cost_bi_component_costs` $$
DROP TRIGGER IF EXISTS `trg_shipping_cost_bu_component_costs` $$
DROP TRIGGER IF EXISTS `trg_shipping_cost_bi_validate_nonnegative` $$
DROP TRIGGER IF EXISTS `trg_shipping_cost_bu_validate_nonnegative` $$

/*
Calculate internal packaging/material cost from package dimensions and weight.
*/
CREATE PROCEDURE `pkg_cost_CalculateMaterialCost`(
    IN p_package_id BINARY(16),
    OUT p_material_cost DECIMAL(12,2)
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_weight_oz DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_length_in DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_width_in DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_height_in DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_longest_dim DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_shortest_dim DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_volume_cubic_in DECIMAL(18,4) DEFAULT NULL;
    DECLARE v_material_cost_raw DECIMAL(18,4) DEFAULT NULL;

    SET p_material_cost = NULL;

    IF p_package_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'pkg_cost_CalculateMaterialCost requires a package_id.';
    END IF;

    SELECT
        p.`weight_oz`,
        p.`length_in`,
        p.`width_in`,
        p.`height_in`
    INTO
        v_weight_oz,
        v_length_in,
        v_width_in,
        v_height_in
    FROM `package` p
    WHERE p.`package_id` = p_package_id;

    IF v_weight_oz IS NULL OR v_weight_oz <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Material cost calculation requires package.weight_oz to be present and greater than 0.';
    END IF;

    IF v_length_in IS NULL OR v_length_in <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Material cost calculation requires package.length_in to be present and greater than 0.';
    END IF;

    IF v_width_in IS NULL OR v_width_in <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Material cost calculation requires package.width_in to be present and greater than 0.';
    END IF;

    IF v_height_in IS NULL OR v_height_in <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Material cost calculation requires package.height_in to be present and greater than 0.';
    END IF;

    SET v_volume_cubic_in = v_length_in * v_width_in * v_height_in;
    SET v_longest_dim = GREATEST(v_length_in, v_width_in, v_height_in);
    SET v_shortest_dim = LEAST(v_length_in, v_width_in, v_height_in);

    SET v_material_cost_raw = 0.75
        + (v_volume_cubic_in * 0.0008)
        + (v_weight_oz * 0.015);

    IF v_shortest_dim > 0 AND (v_longest_dim / v_shortest_dim) >= 4.0 THEN
        SET v_material_cost_raw = v_material_cost_raw + 1.25;
    END IF;

    SET p_material_cost = ROUND(v_material_cost_raw, 2);
END $$

/*
Resolve transportation distance in miles for a package.

Preferred order:
  1. shippingdetails.estimated_delivery_distance when positive.
  2. package_route_plan planned origin/destination facilities.
  3. Fallback facilities derived from current package/business/customer truth.
*/
CREATE PROCEDURE `pkg_cost_GetDistanceMilesForPackage`(
    IN p_package_id BINARY(16),
    OUT p_distance_miles DECIMAL(10,2)
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_estimated_delivery_distance DECIMAL(10,2) DEFAULT NULL;
    DECLARE v_planned_origin_facility_id INT DEFAULT NULL;
    DECLARE v_planned_destination_facility_id INT DEFAULT NULL;
    DECLARE v_origin_facility_id INT DEFAULT NULL;
    DECLARE v_destination_facility_id INT DEFAULT NULL;
    DECLARE v_package_flow_type_name VARCHAR(30) DEFAULT NULL;
    DECLARE v_service_type_name VARCHAR(30) DEFAULT NULL;
    DECLARE v_sender_customer_id BINARY(16) DEFAULT NULL;
    DECLARE v_sender_business_id BINARY(16) DEFAULT NULL;
    DECLARE v_recipient_customer_id BINARY(16) DEFAULT NULL;
    DECLARE v_sender_territory_id INT DEFAULT NULL;
    DECLARE v_recipient_territory_id INT DEFAULT NULL;
    DECLARE v_sender_business_territory_id INT DEFAULT NULL;
    DECLARE v_sender_customer_preferred_facility_id INT DEFAULT NULL;
    DECLARE v_sender_business_preferred_facility_id INT DEFAULT NULL;
    DECLARE v_recipient_preferred_facility_id INT DEFAULT NULL;
    DECLARE v_mail_processing_type_id INT DEFAULT NULL;
    DECLARE v_post_type_id INT DEFAULT NULL;
    DECLARE v_origin_lat DECIMAL(10,6) DEFAULT NULL;
    DECLARE v_origin_lon DECIMAL(10,6) DEFAULT NULL;
    DECLARE v_destination_lat DECIMAL(10,6) DEFAULT NULL;
    DECLARE v_destination_lon DECIMAL(10,6) DEFAULT NULL;
    DECLARE v_distance_meters DECIMAL(18,4) DEFAULT NULL;

    SET p_distance_miles = NULL;

    IF p_package_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'pkg_cost_GetDistanceMilesForPackage requires a package_id.';
    END IF;

    SELECT
        sd.`estimated_delivery_distance`,
        prp.`planned_origin_facility_id`,
        prp.`planned_destination_facility_id`,
        pft.`package_flow_type_name`,
        st.`service_type_name`,
        p.`sender_customer_id`,
        p.`sender_business_id`,
        p.`recipient_customer_id`,
        sd.`sender_territory_id`,
        sd.`recipient_territory_id`
    INTO
        v_estimated_delivery_distance,
        v_planned_origin_facility_id,
        v_planned_destination_facility_id,
        v_package_flow_type_name,
        v_service_type_name,
        v_sender_customer_id,
        v_sender_business_id,
        v_recipient_customer_id,
        v_sender_territory_id,
        v_recipient_territory_id
    FROM `package` p
    LEFT JOIN `shippingdetails` sd
        ON sd.`package_id` = p.`package_id`
    LEFT JOIN `package_route_plan` prp
        ON prp.`package_id` = p.`package_id`
    LEFT JOIN `package_flow_type` pft
        ON pft.`package_flow_type_id` = p.`package_flow_type_id`
    LEFT JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    WHERE p.`package_id` = p_package_id;

    IF v_package_flow_type_name IS NULL
       AND v_service_type_name IS NULL
       AND v_sender_customer_id IS NULL
       AND v_sender_business_id IS NULL
       AND v_recipient_customer_id IS NULL
       AND v_estimated_delivery_distance IS NULL
       AND v_planned_origin_facility_id IS NULL
       AND v_planned_destination_facility_id IS NULL
       AND v_sender_territory_id IS NULL
       AND v_recipient_territory_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Distance calculation requires an existing package and related shipping metadata.';
    END IF;

    IF v_estimated_delivery_distance IS NOT NULL AND v_estimated_delivery_distance > 0 THEN
        SET p_distance_miles = ROUND(v_estimated_delivery_distance, 2);
    END IF;

    IF p_distance_miles IS NULL THEN
        IF v_planned_origin_facility_id IS NOT NULL AND v_planned_destination_facility_id IS NOT NULL THEN
            SET v_origin_facility_id = v_planned_origin_facility_id;
            SET v_destination_facility_id = v_planned_destination_facility_id;
        END IF;
    END IF;

    IF p_distance_miles IS NULL
       AND (v_origin_facility_id IS NULL OR v_destination_facility_id IS NULL) THEN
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

        IF v_sender_customer_id IS NOT NULL THEN
            SELECT
                c.`preferred_facility_id`
            INTO
                v_sender_customer_preferred_facility_id
            FROM `customer` c
            WHERE c.`customer_id` = v_sender_customer_id;
        END IF;

        IF v_sender_business_id IS NOT NULL THEN
            SELECT
                b.`preferred_facility_id`,
                b.`territory_id`
            INTO
                v_sender_business_preferred_facility_id,
                v_sender_business_territory_id
            FROM `business` b
            WHERE b.`business_id` = v_sender_business_id;
        END IF;

        IF v_recipient_customer_id IS NOT NULL THEN
            SELECT
                c.`preferred_facility_id`
            INTO
                v_recipient_preferred_facility_id
            FROM `customer` c
            WHERE c.`customer_id` = v_recipient_customer_id;
        END IF;

        IF v_origin_facility_id IS NULL THEN
            IF v_package_flow_type_name = 'B2C' THEN
                IF v_sender_business_preferred_facility_id IS NOT NULL THEN
                    SELECT f.`facility_id`
                    INTO v_origin_facility_id
                    FROM `facility` f
                    WHERE f.`facility_id` = v_sender_business_preferred_facility_id
                      AND f.`facility_type_id` = v_mail_processing_type_id;
                END IF;

                IF v_origin_facility_id IS NULL THEN
                    SELECT f.`facility_id`
                    INTO v_origin_facility_id
                    FROM `facility` f
                    LEFT JOIN `territory` t
                        ON t.`territory_id` = f.`territory_id`
                    LEFT JOIN `zip_geo` zgf
                        ON zgf.`zip_code` = LEFT(TRIM(t.`zip_code`), 5)
                    LEFT JOIN `territory` src_t
                        ON src_t.`territory_id` = COALESCE(v_sender_territory_id, v_sender_business_territory_id)
                    LEFT JOIN `zip_geo` zgs
                        ON zgs.`zip_code` = LEFT(TRIM(src_t.`zip_code`), 5)
                    WHERE f.`facility_type_id` = v_mail_processing_type_id
                    ORDER BY
                        CASE
                            WHEN COALESCE(v_sender_territory_id, v_sender_business_territory_id) IS NOT NULL
                                 AND f.`territory_id` = COALESCE(v_sender_territory_id, v_sender_business_territory_id)
                            THEN 0
                            ELSE 1
                        END,
                        CASE
                            WHEN zgs.`latitude` IS NOT NULL
                                 AND zgs.`longitude` IS NOT NULL
                                 AND zgf.`latitude` IS NOT NULL
                                 AND zgf.`longitude` IS NOT NULL
                            THEN ST_Distance_Sphere(
                                POINT(zgf.`longitude`, zgf.`latitude`),
                                POINT(zgs.`longitude`, zgs.`latitude`)
                            )
                            ELSE NULL
                        END,
                        f.`facility_id`
                    LIMIT 1;
                END IF;
            ELSEIF v_package_flow_type_name = 'P2P' THEN
                IF v_sender_customer_preferred_facility_id IS NOT NULL THEN
                    SELECT f.`facility_id`
                    INTO v_origin_facility_id
                    FROM `facility` f
                    WHERE f.`facility_id` = v_sender_customer_preferred_facility_id
                      AND f.`facility_type_id` = v_post_type_id;
                END IF;

                IF v_origin_facility_id IS NULL THEN
                    SELECT f.`facility_id`
                    INTO v_origin_facility_id
                    FROM `facility` f
                    LEFT JOIN `territory` t
                        ON t.`territory_id` = f.`territory_id`
                    LEFT JOIN `zip_geo` zgf
                        ON zgf.`zip_code` = LEFT(TRIM(t.`zip_code`), 5)
                    LEFT JOIN `territory` src_t
                        ON src_t.`territory_id` = v_sender_territory_id
                    LEFT JOIN `zip_geo` zgs
                        ON zgs.`zip_code` = LEFT(TRIM(src_t.`zip_code`), 5)
                    WHERE f.`facility_type_id` = v_post_type_id
                    ORDER BY
                        CASE
                            WHEN v_sender_territory_id IS NOT NULL AND f.`territory_id` = v_sender_territory_id THEN 0
                            ELSE 1
                        END,
                        CASE
                            WHEN zgs.`latitude` IS NOT NULL
                                 AND zgs.`longitude` IS NOT NULL
                                 AND zgf.`latitude` IS NOT NULL
                                 AND zgf.`longitude` IS NOT NULL
                            THEN ST_Distance_Sphere(
                                POINT(zgf.`longitude`, zgf.`latitude`),
                                POINT(zgs.`longitude`, zgs.`latitude`)
                            )
                            ELSE NULL
                        END,
                        f.`facility_id`
                    LIMIT 1;
                END IF;
            END IF;
        END IF;

        IF v_destination_facility_id IS NULL THEN
            IF v_recipient_preferred_facility_id IS NOT NULL THEN
                SELECT f.`facility_id`
                INTO v_destination_facility_id
                FROM `facility` f
                WHERE f.`facility_id` = v_recipient_preferred_facility_id;
            END IF;

            IF v_destination_facility_id IS NULL THEN
                /*
                The current schema has service types Delivery, Pickup, and SmartLocker.
                For cost fallback we prefer a customer-facing destination facility and
                use Post Office geography when no route plan is available.
                */
                SELECT f.`facility_id`
                INTO v_destination_facility_id
                FROM `facility` f
                LEFT JOIN `territory` t
                    ON t.`territory_id` = f.`territory_id`
                LEFT JOIN `zip_geo` zgf
                    ON zgf.`zip_code` = LEFT(TRIM(t.`zip_code`), 5)
                LEFT JOIN `territory` dst_t
                    ON dst_t.`territory_id` = v_recipient_territory_id
                LEFT JOIN `zip_geo` zgd
                    ON zgd.`zip_code` = LEFT(TRIM(dst_t.`zip_code`), 5)
                WHERE f.`facility_type_id` = v_post_type_id
                ORDER BY
                    CASE
                        WHEN v_recipient_territory_id IS NOT NULL AND f.`territory_id` = v_recipient_territory_id THEN 0
                        ELSE 1
                    END,
                    CASE
                        WHEN zgd.`latitude` IS NOT NULL
                             AND zgd.`longitude` IS NOT NULL
                             AND zgf.`latitude` IS NOT NULL
                             AND zgf.`longitude` IS NOT NULL
                        THEN ST_Distance_Sphere(
                            POINT(zgf.`longitude`, zgf.`latitude`),
                            POINT(zgd.`longitude`, zgd.`latitude`)
                        )
                        ELSE NULL
                    END,
                    f.`facility_id`
                LIMIT 1;
            END IF;
        END IF;
    END IF;

    IF p_distance_miles IS NULL THEN
        SELECT
            zgo.`latitude`,
            zgo.`longitude`
        INTO
            v_origin_lat,
            v_origin_lon
        FROM `facility` fo
        LEFT JOIN `territory` to_territory
            ON to_territory.`territory_id` = fo.`territory_id`
        LEFT JOIN `zip_geo` zgo
            ON zgo.`zip_code` = LEFT(TRIM(to_territory.`zip_code`), 5)
        WHERE fo.`facility_id` = v_origin_facility_id;

        SELECT
            zgd.`latitude`,
            zgd.`longitude`
        INTO
            v_destination_lat,
            v_destination_lon
        FROM `facility` fd
        LEFT JOIN `territory` td_territory
            ON td_territory.`territory_id` = fd.`territory_id`
        LEFT JOIN `zip_geo` zgd
            ON zgd.`zip_code` = LEFT(TRIM(td_territory.`zip_code`), 5)
        WHERE fd.`facility_id` = v_destination_facility_id;

        IF v_origin_lat IS NOT NULL
           AND v_origin_lon IS NOT NULL
           AND v_destination_lat IS NOT NULL
           AND v_destination_lon IS NOT NULL THEN
            SET v_distance_meters = ST_Distance_Sphere(
                POINT(v_origin_lon, v_origin_lat),
                POINT(v_destination_lon, v_destination_lat)
            );

            SET p_distance_miles = ROUND(v_distance_meters / 1609.344, 2);
        END IF;
    END IF;

    IF p_distance_miles IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Unable to resolve package transportation distance from shippingdetails, route plan, or facility geography.';
    END IF;
END $$

/*
Calculate internal transportation cost from distance, weight, and service type.
*/
CREATE PROCEDURE `pkg_cost_CalculateTransportationCost`(
    IN p_package_id BINARY(16),
    OUT p_transportation_cost DECIMAL(12,2)
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_weight_oz DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_service_type_name VARCHAR(30) DEFAULT NULL;
    DECLARE v_distance_miles DECIMAL(10,2) DEFAULT NULL;
    DECLARE v_transportation_cost_raw DECIMAL(18,4) DEFAULT NULL;

    SET p_transportation_cost = NULL;

    IF p_package_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'pkg_cost_CalculateTransportationCost requires a package_id.';
    END IF;

    SELECT
        p.`weight_oz`,
        st.`service_type_name`
    INTO
        v_weight_oz,
        v_service_type_name
    FROM `package` p
    LEFT JOIN `service_type` st
        ON st.`service_type_id` = p.`service_type_id`
    WHERE p.`package_id` = p_package_id;

    IF v_weight_oz IS NULL OR v_weight_oz <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Transportation cost calculation requires package.weight_oz to be present and greater than 0.';
    END IF;

    CALL `pkg_cost_GetDistanceMilesForPackage`(p_package_id, v_distance_miles);

    SET v_transportation_cost_raw = 1.50
        + (v_distance_miles * 0.035)
        + ((v_weight_oz / 16.0) * 0.12);

    SET v_transportation_cost_raw = v_transportation_cost_raw
        + CASE
            WHEN v_service_type_name = 'Delivery' THEN 1.50
            WHEN v_service_type_name = 'Pickup' THEN 0.40
            WHEN v_service_type_name = 'SmartLocker' THEN 0.75
            ELSE 0.75
          END;

    SET p_transportation_cost = ROUND(v_transportation_cost_raw, 2);
END $$

/*
Calculate the customer-facing shipping charge from internal component costs.
*/
CREATE PROCEDURE `pkg_cost_CalculateActualShippingCharge`(
    IN p_package_id BINARY(16),
    IN p_material_cost DECIMAL(12,2),
    IN p_transportation_cost DECIMAL(12,2),
    OUT p_actual_shipping_charge DECIMAL(8,2)
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_internal_cost DECIMAL(18,4) DEFAULT NULL;

    SET p_actual_shipping_charge = NULL;

    IF p_package_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'pkg_cost_CalculateActualShippingCharge requires a package_id.';
    END IF;

    IF p_material_cost IS NULL OR p_material_cost < 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Actual shipping charge calculation requires a nonnegative material cost.';
    END IF;

    IF p_transportation_cost IS NULL OR p_transportation_cost < 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Actual shipping charge calculation requires a nonnegative transportation cost.';
    END IF;

    SET v_internal_cost = p_material_cost + p_transportation_cost;

    SET p_actual_shipping_charge = ROUND(
        GREATEST(v_internal_cost + 1.00, v_internal_cost * 1.25),
        2
    );
END $$

/*
Insert or update the shipping_cost row for a package and return a summary.
*/
CREATE PROCEDURE `pkg_cost_UpsertShippingCost`(
    IN p_package_id BINARY(16)
)
SQL SECURITY INVOKER
BEGIN
    DECLARE v_material_cost DECIMAL(12,2) DEFAULT NULL;
    DECLARE v_transportation_cost DECIMAL(12,2) DEFAULT NULL;
    DECLARE v_actual_shipping_charge DECIMAL(8,2) DEFAULT NULL;
    DECLARE v_margin DECIMAL(12,2) DEFAULT NULL;

    IF p_package_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'pkg_cost_UpsertShippingCost requires a package_id.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM `package` p
        WHERE p.`package_id` = p_package_id
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'pkg_cost_UpsertShippingCost requires an existing package.';
    END IF;

    CALL `pkg_cost_CalculateMaterialCost`(p_package_id, v_material_cost);
    CALL `pkg_cost_CalculateTransportationCost`(p_package_id, v_transportation_cost);
    CALL `pkg_cost_CalculateActualShippingCharge`(
        p_package_id,
        v_material_cost,
        v_transportation_cost,
        v_actual_shipping_charge
    );

    SET v_margin = ROUND(v_actual_shipping_charge - (v_material_cost + v_transportation_cost), 2);

    INSERT INTO `shipping_cost` (
        `package_id`,
        `actual_shipping_charge`,
        `material_cost`,
        `transportation_cost`,
        `charge_source`,
        `charge_recorded_at`
    )
    VALUES (
        p_package_id,
        v_actual_shipping_charge,
        v_material_cost,
        v_transportation_cost,
        'pkg_cost_UpsertShippingCost',
        CURRENT_TIMESTAMP
    )
    ON DUPLICATE KEY UPDATE
        `actual_shipping_charge` = VALUES(`actual_shipping_charge`),
        `material_cost` = VALUES(`material_cost`),
        `transportation_cost` = VALUES(`transportation_cost`),
        `charge_source` = VALUES(`charge_source`),
        `charge_recorded_at` = VALUES(`charge_recorded_at`);

    SELECT
        HEX(p_package_id) AS `package_id_hex`,
        v_material_cost AS `material_cost`,
        v_transportation_cost AS `transportation_cost`,
        v_actual_shipping_charge AS `actual_shipping_charge`,
        v_margin AS `margin`;
END $$

/*
Manual wrapper for recalculation after package dimensions or routing change.
*/
CREATE PROCEDURE `pkg_cost_RecalculateShippingCost`(
    IN p_package_id BINARY(16)
)
SQL SECURITY INVOKER
BEGIN
    CALL `pkg_cost_UpsertShippingCost`(p_package_id);
END $$

/*
Replacement triggers: validate only nonnegative values and do not enforce
profitability or recompute component costs.
*/
CREATE TRIGGER `trg_shipping_cost_bi_validate_nonnegative`
BEFORE INSERT ON `shipping_cost`
FOR EACH ROW
BEGIN
    IF NEW.`actual_shipping_charge` IS NULL OR NEW.`actual_shipping_charge` < 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'shipping_cost.actual_shipping_charge must be nonnegative.';
    END IF;

    IF NEW.`material_cost` IS NULL OR NEW.`material_cost` < 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'shipping_cost.material_cost must be nonnegative.';
    END IF;

    IF NEW.`transportation_cost` IS NULL OR NEW.`transportation_cost` < 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'shipping_cost.transportation_cost must be nonnegative.';
    END IF;
END $$

CREATE TRIGGER `trg_shipping_cost_bu_validate_nonnegative`
BEFORE UPDATE ON `shipping_cost`
FOR EACH ROW
BEGIN
    IF NEW.`actual_shipping_charge` IS NULL OR NEW.`actual_shipping_charge` < 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'shipping_cost.actual_shipping_charge must be nonnegative.';
    END IF;

    IF NEW.`material_cost` IS NULL OR NEW.`material_cost` < 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'shipping_cost.material_cost must be nonnegative.';
    END IF;

    IF NEW.`transportation_cost` IS NULL OR NEW.`transportation_cost` < 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'shipping_cost.transportation_cost must be nonnegative.';
    END IF;
END $$

DELIMITER ;

/*
Verification queries and sample usage.
*/
SELECT
    COUNT(*) AS `negative_shipping_cost_rows`
FROM `shipping_cost` sc
WHERE sc.`actual_shipping_charge` < 0
   OR sc.`material_cost` < 0
   OR sc.`transportation_cost` < 0;

SELECT
    COUNT(*) AS `packages_missing_shipping_cost`
FROM `package` p
LEFT JOIN `shipping_cost` sc
    ON sc.`package_id` = p.`package_id`
WHERE sc.`package_id` IS NULL;

SELECT
    HEX(p.`package_id`) AS `package_id_hex`,
    pft.`package_flow_type_name`,
    st.`service_type_name`,
    p.`weight_oz`,
    p.`length_in`,
    p.`width_in`,
    p.`height_in`,
    sd.`estimated_delivery_distance`,
    prp.`planned_origin_facility_id`,
    prp.`planned_destination_facility_id`
FROM `package` p
LEFT JOIN `package_flow_type` pft
    ON pft.`package_flow_type_id` = p.`package_flow_type_id`
LEFT JOIN `service_type` st
    ON st.`service_type_id` = p.`service_type_id`
LEFT JOIN `shippingdetails` sd
    ON sd.`package_id` = p.`package_id`
LEFT JOIN `package_route_plan` prp
    ON prp.`package_id` = p.`package_id`
WHERE p.`weight_oz` > 0
  AND p.`length_in` > 0
  AND p.`width_in` > 0
  AND p.`height_in` > 0
  AND (
      sd.`estimated_delivery_distance` > 0
      OR (
          prp.`planned_origin_facility_id` IS NOT NULL
          AND prp.`planned_destination_facility_id` IS NOT NULL
      )
  )
ORDER BY p.`received_date` DESC
LIMIT 10;

/*
Sample manual call:
CALL `pkg_cost_UpsertShippingCost`(
    UNHEX(REPLACE('xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx', '-', ''))
);
*/

SELECT
    `ROUTINE_SCHEMA`,
    `ROUTINE_NAME`,
    `ROUTINE_TYPE`
FROM `information_schema`.`ROUTINES`
WHERE `ROUTINE_SCHEMA` = 'postal_bi_system'
  AND `ROUTINE_TYPE` = 'PROCEDURE'
  AND `ROUTINE_NAME` IN (
      'pkg_cost_CalculateMaterialCost',
      'pkg_cost_GetDistanceMilesForPackage',
      'pkg_cost_CalculateTransportationCost',
      'pkg_cost_CalculateActualShippingCharge',
      'pkg_cost_UpsertShippingCost',
      'pkg_cost_RecalculateShippingCost'
  )
ORDER BY `ROUTINE_NAME`;

SELECT
    `TRIGGER_NAME`,
    `EVENT_MANIPULATION`,
    `ACTION_TIMING`
FROM `information_schema`.`TRIGGERS`
WHERE `TRIGGER_SCHEMA` = 'postal_bi_system'
  AND `EVENT_OBJECT_TABLE` = 'shipping_cost'
ORDER BY `TRIGGER_NAME`;
