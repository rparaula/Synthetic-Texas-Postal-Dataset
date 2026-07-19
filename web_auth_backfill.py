from __future__ import annotations

import csv
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import pandas as pd


DEFAULT_INPUT_DIR = Path(
    r"C:\Users\Ryan\OneDrive\Computer Science\Postal Supply Chain BI System\Simulated Ingestion\Populated Tables"
)
DEFAULT_SCHEMA_DIR = Path(r"C:\Users\Ryan\OneDrive\Documents\dumps\DemoOLTP")
DEFAULT_OUTPUT_DIR = Path("./generated_login_backfill")

AUTH_EXPORT_FILES = {
    "user_logins_export": ("user_logins.csv", ";"),
    "user_roles_export": ("user_roles.csv", ";"),
    "roles": ("roles.csv", ";"),
}

SOURCE_FILES = {
    "customers": ("customers.csv", ","),
    "employee": ("employee.csv", ";"),
    "departments": ("departments.csv", ";"),
    "department_types": ("department_types.csv", ";"),
    "facility": ("facility.csv", ";"),
    "facility_type": ("facility_type.csv", ";"),
}

EXPECTED_ROLE_CODES = {
    "Customer",
    "Employee",
    "DepartmentManager",
    "FacilityManager",
    "WebAdmin",
    "ReportAnalyst",
    "ReportAdmin",
}


@dataclass
class BackfillConfig:
    input_dir: Path = DEFAULT_INPUT_DIR
    schema_dir: Path = DEFAULT_SCHEMA_DIR
    output_dir: Path = DEFAULT_OUTPUT_DIR
    manual_roles_by_employee_id: dict[str, list[str]] = field(default_factory=dict)
    manual_roles_by_email: dict[str, list[str]] = field(default_factory=dict)


def normalize_text(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, float) and pd.isna(value):
        return ""
    return str(value).strip()


def normalize_space(value: Any) -> str:
    return re.sub(r"\s+", " ", normalize_text(value)).strip()


def normalize_email(value: Any) -> str:
    return normalize_text(value).lower()


def clean_customer_password_token(customer_id: Any) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9]", "", normalize_text(customer_id)).lower()
    return (cleaned[:8] or "customer").ljust(8, "0")


def build_customer_password(customer_id: Any) -> str:
    return f"Cust-{clean_customer_password_token(customer_id)}!"


def build_employee_password(employee_id: Any) -> str:
    employee_number = int(normalize_text(employee_id))
    return f"Emp-{employee_number:06d}!"


def split_full_name(full_name: Any) -> tuple[str, str]:
    name = normalize_space(full_name)
    if not name:
        return "", ""
    parts = name.split(" ")
    if len(parts) == 1:
        return parts[0], ""
    return parts[0], parts[-1]


def ensure_files_exist(config: BackfillConfig) -> None:
    expected_paths = [config.input_dir / name for name, _ in SOURCE_FILES.values()]
    expected_paths.extend(config.input_dir / name for name, _ in AUTH_EXPORT_FILES.values())
    expected_paths.extend(
        [
            config.schema_dir / "postal_bi_system_user_logins.sql",
            config.schema_dir / "postal_bi_system_user_roles.sql",
            config.schema_dir / "postal_bi_system_roles.sql",
        ]
    )
    missing = [str(path) for path in expected_paths if not path.exists()]
    if missing:
        raise FileNotFoundError(
            "Missing required input files:\n" + "\n".join(sorted(missing))
        )


def read_csv_file(path: Path, delimiter: str) -> pd.DataFrame:
    return pd.read_csv(path, sep=delimiter, dtype=str, keep_default_na=False)


def load_input_tables(config: BackfillConfig) -> dict[str, pd.DataFrame]:
    ensure_files_exist(config)
    tables: dict[str, pd.DataFrame] = {}

    for label, (filename, delimiter) in SOURCE_FILES.items():
        tables[label] = read_csv_file(config.input_dir / filename, delimiter)

    for label, (filename, delimiter) in AUTH_EXPORT_FILES.items():
        tables[label] = read_csv_file(config.input_dir / filename, delimiter)

    return tables


def require_columns(frame: pd.DataFrame, required_columns: list[str], label: str) -> None:
    missing = [column for column in required_columns if column not in frame.columns]
    if missing:
        raise ValueError(f"{label} is missing required columns: {missing}")


def parse_sql_table_columns(sql_path: Path, table_name: str) -> list[str]:
    sql_text = sql_path.read_text(encoding="utf-8")
    table_match = re.search(
        rf"CREATE TABLE `{re.escape(table_name)}` \((.*?)\)\s*ENGINE=",
        sql_text,
        flags=re.S,
    )
    if not table_match:
        raise ValueError(f"Could not find CREATE TABLE block for {table_name} in {sql_path}")

    block = table_match.group(1)
    columns = []
    for line in block.splitlines():
        column_match = re.match(r"\s*`([^`]+)`\s+", line)
        if column_match:
            columns.append(column_match.group(1))
    return columns


def inspect_detected_schemas(
    tables: dict[str, pd.DataFrame], config: BackfillConfig
) -> pd.DataFrame:
    schema_checks = [
        (
            "user_logins",
            list(tables["user_logins_export"].columns),
            parse_sql_table_columns(config.schema_dir / "postal_bi_system_user_logins.sql", "user_logins"),
        ),
        (
            "user_roles",
            list(tables["user_roles_export"].columns),
            parse_sql_table_columns(config.schema_dir / "postal_bi_system_user_roles.sql", "user_roles"),
        ),
        (
            "roles",
            list(tables["roles"].columns),
            parse_sql_table_columns(config.schema_dir / "postal_bi_system_roles.sql", "roles"),
        ),
    ]

    rows = []
    for table_name, export_columns, sql_columns in schema_checks:
        rows.append(
            {
                "table_name": table_name,
                "export_columns": ", ".join(export_columns),
                "sql_columns": ", ".join(sql_columns),
                "column_order_matches_sql": export_columns == sql_columns,
            }
        )

    for label, frame in tables.items():
        if label in {"user_logins_export", "user_roles_export", "roles"}:
            continue
        rows.append(
            {
                "table_name": label,
                "export_columns": ", ".join(frame.columns),
                "sql_columns": "",
                "column_order_matches_sql": "",
            }
        )

    return pd.DataFrame(rows)


def _write_issue_report(path: Path, frame: pd.DataFrame) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    frame.to_csv(path, index=False)


def validate_source_email_uniqueness(
    tables: dict[str, pd.DataFrame], config: BackfillConfig
) -> pd.DataFrame:
    customers = tables["customers"].copy()
    employee = tables["employee"].copy()

    require_columns(customers, ["customer_id", "email"], "customers.csv")
    require_columns(employee, ["employee_id", "email"], "employee.csv")

    customers["normalized_email"] = customers["email"].map(normalize_email)
    employee["normalized_email"] = employee["email"].map(normalize_email)

    customer_blank = customers[customers["normalized_email"] == ""].copy()
    employee_blank = employee[employee["normalized_email"] == ""].copy()
    customer_dupes = customers[customers["normalized_email"].duplicated(keep=False)].copy()
    employee_dupes = employee[employee["normalized_email"].duplicated(keep=False)].copy()
    overlap = customers.merge(
        employee,
        on="normalized_email",
        how="inner",
        suffixes=("_customer", "_employee"),
    )

    failure_messages: list[str] = []
    if not customer_blank.empty:
        _write_issue_report(
            config.output_dir / "customer_missing_email_report.csv",
            customer_blank[["customer_id", "email", "normalized_email"]],
        )
        failure_messages.append(
            f"customers.csv contains {len(customer_blank)} blank email values."
        )
    if not employee_blank.empty:
        _write_issue_report(
            config.output_dir / "employee_missing_email_report.csv",
            employee_blank[["employee_id", "email", "normalized_email"]],
        )
        failure_messages.append(
            f"employee.csv contains {len(employee_blank)} blank email values."
        )
    if not customer_dupes.empty:
        _write_issue_report(
            config.output_dir / "customer_duplicate_email_report.csv",
            customer_dupes[["customer_id", "email", "normalized_email"]].sort_values(
                ["normalized_email", "customer_id"]
            ),
        )
        failure_messages.append(
            f"customers.csv contains {customer_dupes['normalized_email'].nunique()} duplicate normalized email groups."
        )
    if not employee_dupes.empty:
        _write_issue_report(
            config.output_dir / "employee_duplicate_email_report.csv",
            employee_dupes[["employee_id", "email", "normalized_email"]].sort_values(
                ["normalized_email", "employee_id"]
            ),
        )
        failure_messages.append(
            f"employee.csv contains {employee_dupes['normalized_email'].nunique()} duplicate normalized email groups."
        )
    if not overlap.empty:
        _write_issue_report(
            config.output_dir / "cross_population_email_overlap_report.csv",
            overlap[
                [
                    "normalized_email",
                    "customer_id",
                    "email_customer",
                    "employee_id",
                    "email_employee",
                ]
            ].sort_values(["normalized_email", "customer_id", "employee_id"]),
        )
        failure_messages.append(
            f"Customer and employee emails overlap for {overlap['normalized_email'].nunique()} normalized email values."
        )

    summary_rows = [
        {"metric": "customer_rows", "value": len(customers)},
        {"metric": "employee_rows", "value": len(employee)},
        {"metric": "customer_blank_email_count", "value": len(customer_blank)},
        {"metric": "employee_blank_email_count", "value": len(employee_blank)},
        {"metric": "customer_duplicate_email_groups", "value": customer_dupes["normalized_email"].nunique()},
        {"metric": "employee_duplicate_email_groups", "value": employee_dupes["normalized_email"].nunique()},
        {"metric": "cross_population_email_overlap_groups", "value": overlap["normalized_email"].nunique()},
    ]
    validation_frame = pd.DataFrame(summary_rows)

    if failure_messages:
        joined = "\n".join(failure_messages)
        raise ValueError(f"Email validation failed:\n{joined}")

    return validation_frame


def _prepare_customer_frame(customers: pd.DataFrame) -> pd.DataFrame:
    customer_frame = customers.copy()
    require_columns(
        customer_frame,
        ["customer_id", "email", "first_name", "last_name"],
        "customers.csv",
    )
    customer_frame["customer_id"] = customer_frame["customer_id"].map(normalize_text)
    customer_frame["email"] = customer_frame["email"].map(normalize_email)
    customer_frame["first_name"] = customer_frame["first_name"].map(normalize_space)
    customer_frame["last_name"] = customer_frame["last_name"].map(normalize_space)
    customer_frame = customer_frame.sort_values("customer_id").reset_index(drop=True)
    customer_frame["user_id"] = pd.RangeIndex(start=1, stop=len(customer_frame) + 1)
    customer_frame["username"] = customer_frame["email"]
    customer_frame["password_hash"] = customer_frame["customer_id"].map(build_customer_password)
    customer_frame["is_active"] = 1
    return customer_frame


def generate_customer_login_rows(
    tables: dict[str, pd.DataFrame]
) -> tuple[pd.DataFrame, pd.DataFrame]:
    customer_frame = _prepare_customer_frame(tables["customers"])
    login_rows = customer_frame[
        ["user_id", "username", "password_hash", "email", "is_active", "first_name", "last_name"]
    ].copy()
    mapping_rows = customer_frame[["customer_id", "user_id"]].copy()
    return login_rows, mapping_rows


def _prepare_employee_frame(employee: pd.DataFrame, customer_count: int) -> pd.DataFrame:
    employee_frame = employee.copy()
    require_columns(
        employee_frame,
        ["employee_id", "department_id", "full_name", "email", "user_id"],
        "employee.csv",
    )
    employee_frame["employee_id"] = employee_frame["employee_id"].map(normalize_text)
    employee_frame["department_id"] = employee_frame["department_id"].map(normalize_text)
    employee_frame["email"] = employee_frame["email"].map(normalize_email)
    employee_frame["full_name"] = employee_frame["full_name"].map(normalize_space)
    employee_frame["employee_id_numeric"] = pd.to_numeric(employee_frame["employee_id"], errors="raise")
    employee_frame = employee_frame.sort_values(["employee_id_numeric", "employee_id"]).reset_index(drop=True)
    employee_frame["user_id"] = pd.RangeIndex(
        start=customer_count + 1, stop=customer_count + len(employee_frame) + 1
    )
    split_names = employee_frame["full_name"].map(split_full_name)
    employee_frame["first_name"] = split_names.map(lambda values: values[0])
    employee_frame["last_name"] = split_names.map(lambda values: values[1])
    employee_frame["username"] = employee_frame["email"]
    employee_frame["password_hash"] = employee_frame["employee_id"].map(build_employee_password)
    employee_frame["is_active"] = 1
    return employee_frame


def generate_employee_login_rows(
    tables: dict[str, pd.DataFrame], customer_count: int
) -> tuple[pd.DataFrame, pd.DataFrame, list[str]]:
    employee_source = tables["employee"].copy()
    employee_frame = _prepare_employee_frame(employee_source, customer_count)
    warnings: list[str] = []

    existing_user_ids = employee_source["user_id"].map(normalize_text)
    nonzero_existing = existing_user_ids[(existing_user_ids != "") & (existing_user_ids != "0")]
    if not nonzero_existing.empty:
        warnings.append(
            f"employee.csv contains {len(nonzero_existing)} existing nonzero user_id values; generated backfill ignores them and rebuilds deterministic user IDs."
        )

    login_rows = employee_frame[
        ["user_id", "username", "password_hash", "email", "is_active", "first_name", "last_name"]
    ].copy()
    mapping_rows = employee_frame[["employee_id", "user_id"]].copy()
    return login_rows, mapping_rows, warnings


def combine_and_validate_user_logins(
    user_logins_export_columns: list[str],
    customer_login_rows: pd.DataFrame,
    employee_login_rows: pd.DataFrame,
) -> pd.DataFrame:
    combined = pd.concat([customer_login_rows, employee_login_rows], ignore_index=True)
    combined = combined[user_logins_export_columns].copy()

    validations = {
        "user_id": combined["user_id"].duplicated().any(),
        "email": combined["email"].duplicated().any(),
        "username": combined["username"].duplicated().any(),
        "username_email_mismatch": (combined["username"] != combined["email"]).any(),
    }
    failures = [name for name, failed in validations.items() if failed]
    if failures:
        raise ValueError(f"user_logins_backfill validation failed for checks: {failures}")

    return combined


def resolve_role_ids(tables: dict[str, pd.DataFrame]) -> dict[str, int]:
    roles = tables["roles"].copy()
    require_columns(roles, ["role_id", "role_code"], "roles.csv")
    roles["role_code"] = roles["role_code"].map(normalize_text)
    roles["role_id"] = pd.to_numeric(roles["role_id"], errors="raise")
    role_lookup = dict(zip(roles["role_code"], roles["role_id"]))

    missing_codes = sorted(EXPECTED_ROLE_CODES.difference(role_lookup))
    if missing_codes:
        raise ValueError(f"roles.csv is missing required role codes: {missing_codes}")

    return role_lookup


def _normalize_manual_role_map(role_map: dict[str, list[str]]) -> dict[str, list[str]]:
    normalized: dict[str, list[str]] = {}
    for key, values in role_map.items():
        normalized[normalize_text(key)] = [normalize_text(value) for value in values if normalize_text(value)]
    return normalized


def generate_user_role_rows(
    tables: dict[str, pd.DataFrame],
    role_lookup: dict[str, int],
    customer_user_map: pd.DataFrame,
    employee_user_map: pd.DataFrame,
    config: BackfillConfig,
    user_roles_export_columns: list[str],
) -> pd.DataFrame:
    departments = tables["departments"].copy()
    facility = tables["facility"].copy()
    facility_type = tables["facility_type"].copy()

    require_columns(departments, ["department_id", "facility_id", "manager_employee_id"], "departments.csv")
    require_columns(facility, ["facility_id", "facility_type_id", "manager_employee_id"], "facility.csv")
    require_columns(facility_type, ["facility_type_id", "facility_type_name"], "facility_type.csv")

    department_manager_ids = {
        normalize_text(value)
        for value in departments["manager_employee_id"]
        if normalize_text(value) not in {"", "0"}
    }
    facility_manager_ids = {
        normalize_text(value)
        for value in facility["manager_employee_id"]
        if normalize_text(value) not in {"", "0"}
    }

    departments["department_id"] = departments["department_id"].map(normalize_text)
    departments["facility_id"] = departments["facility_id"].map(normalize_text)
    facility["facility_id"] = facility["facility_id"].map(normalize_text)
    facility["facility_type_id"] = facility["facility_type_id"].map(normalize_text)
    facility_type["facility_type_id"] = facility_type["facility_type_id"].map(normalize_text)
    facility_type["normalized_facility_type_name"] = facility_type["facility_type_name"].map(
        lambda value: normalize_space(value).lower()
    )

    employee_roles = employee_user_map.copy()
    employee_roles["department_id"] = employee_roles["department_id"].map(normalize_text)
    employee_roles["employee_id"] = employee_roles["employee_id"].map(normalize_text)
    employee_roles["email"] = employee_roles["email"].map(normalize_email)

    employee_roles = employee_roles.merge(
        departments[["department_id", "facility_id"]],
        on="department_id",
        how="left",
        validate="many_to_one",
    )
    employee_roles = employee_roles.merge(
        facility[["facility_id", "facility_type_id"]],
        on="facility_id",
        how="left",
        validate="many_to_one",
    )
    employee_roles = employee_roles.merge(
        facility_type[["facility_type_id", "normalized_facility_type_name"]],
        on="facility_type_id",
        how="left",
        validate="many_to_one",
    )

    role_assignments: list[dict[str, Any]] = []

    for row in customer_user_map.itertuples(index=False):
        role_assignments.append({"user_id": int(row.user_id), "role_code": "Customer"})

    for row in employee_roles.itertuples(index=False):
        user_id = int(row.user_id)
        employee_id = normalize_text(row.employee_id)
        role_assignments.append({"user_id": user_id, "role_code": "Employee"})
        if employee_id in department_manager_ids:
            role_assignments.append({"user_id": user_id, "role_code": "DepartmentManager"})
        if employee_id in facility_manager_ids:
            role_assignments.append({"user_id": user_id, "role_code": "FacilityManager"})
        if normalize_text(row.normalized_facility_type_name) == "administrative office":
            role_assignments.append({"user_id": user_id, "role_code": "ReportAnalyst"})

    manual_by_employee_id = _normalize_manual_role_map(config.manual_roles_by_employee_id)
    manual_by_email = {
        normalize_email(email): [normalize_text(role_code) for role_code in role_codes if normalize_text(role_code)]
        for email, role_codes in config.manual_roles_by_email.items()
    }

    employee_lookup = employee_roles.set_index("employee_id", drop=False)
    email_lookup = employee_roles.set_index("email", drop=False)

    for employee_id, role_codes in manual_by_employee_id.items():
        if employee_id not in employee_lookup.index:
            raise ValueError(f"Manual role override references unknown employee_id: {employee_id}")
        user_id = int(employee_lookup.loc[employee_id, "user_id"])
        for role_code in role_codes:
            role_assignments.append({"user_id": user_id, "role_code": role_code})

    for email, role_codes in manual_by_email.items():
        if email not in email_lookup.index:
            raise ValueError(f"Manual role override references unknown employee email: {email}")
        user_id = int(email_lookup.loc[email, "user_id"])
        for role_code in role_codes:
            role_assignments.append({"user_id": user_id, "role_code": role_code})

    assignments = pd.DataFrame(role_assignments).drop_duplicates()
    assignments["role_id"] = assignments["role_code"].map(role_lookup)

    missing_role_ids = assignments[assignments["role_id"].isna()]
    if not missing_role_ids.empty:
        missing_codes = sorted(missing_role_ids["role_code"].unique())
        raise ValueError(f"Could not resolve role IDs for role codes: {missing_codes}")

    valid_user_ids = set(pd.concat([customer_user_map["user_id"], employee_user_map["user_id"]]).astype(int))
    orphan_assignments = assignments[~assignments["user_id"].isin(valid_user_ids)]
    if not orphan_assignments.empty:
        raise ValueError("Found role assignments pointing to non-generated user IDs.")

    assignments["role_id"] = assignments["role_id"].astype(int)
    assignments = assignments.sort_values(["user_id", "role_id"]).reset_index(drop=True)
    assignments["user_role_id"] = pd.RangeIndex(start=1, stop=len(assignments) + 1)
    assignments = assignments[user_roles_export_columns].copy()

    if assignments.duplicated(subset=["user_id", "role_id"]).any():
        raise ValueError("Duplicate (user_id, role_id) pairs were generated.")
    if assignments["user_role_id"].duplicated().any():
        raise ValueError("Duplicate user_role_id values were generated.")

    return assignments


def generate_mapping_frames(
    customer_user_map: pd.DataFrame, employee_user_map: pd.DataFrame
) -> tuple[pd.DataFrame, pd.DataFrame]:
    return (
        customer_user_map[["customer_id", "user_id"]].copy(),
        employee_user_map[["employee_id", "user_id"]].copy(),
    )


def generate_validation_summary(
    tables: dict[str, pd.DataFrame],
    email_validation_frame: pd.DataFrame,
    user_logins_backfill: pd.DataFrame,
    user_roles_backfill: pd.DataFrame,
    customer_user_map: pd.DataFrame,
    employee_user_map: pd.DataFrame,
    role_lookup: dict[str, int],
    warnings: list[str],
    output_paths: dict[str, Path],
) -> pd.DataFrame:
    reverse_role_lookup = {role_id: role_code for role_code, role_id in role_lookup.items()}
    role_counts = (
        user_roles_backfill["role_id"]
        .map(reverse_role_lookup)
        .value_counts()
        .sort_index()
    )

    summary_rows: list[dict[str, Any]] = [
        {"metric": "customers_loaded", "value": len(tables["customers"])},
        {"metric": "employees_loaded", "value": len(tables["employee"])},
        {"metric": "generated_user_logins", "value": len(user_logins_backfill)},
        {"metric": "generated_user_role_assignments", "value": len(user_roles_backfill)},
        {"metric": "customer_user_id_mappings", "value": len(customer_user_map)},
        {"metric": "employee_user_id_mappings", "value": len(employee_user_map)},
        {"metric": "duplicate_email_count", "value": 0},
        {"metric": "username_email_mismatch_count", "value": int((user_logins_backfill["username"] != user_logins_backfill["email"]).sum())},
    ]

    summary_rows.extend(email_validation_frame.to_dict("records"))

    for role_code in sorted(EXPECTED_ROLE_CODES):
        summary_rows.append(
            {
                "metric": f"role_assignments_{role_code}",
                "value": int(role_counts.get(role_code, 0)),
            }
        )

    for index, warning in enumerate(warnings, start=1):
        summary_rows.append({"metric": f"warning_{index}", "value": warning})

    for label, path in output_paths.items():
        summary_rows.append({"metric": f"output_path_{label}", "value": str(path.resolve())})

    return pd.DataFrame(summary_rows)


def generate_import_validation_queries_sql(
    user_logins_backfill: pd.DataFrame,
    user_roles_backfill: pd.DataFrame,
    role_lookup: dict[str, int],
) -> str:
    expected_user_logins = len(user_logins_backfill)
    expected_user_roles = len(user_roles_backfill)

    role_count_lines = []
    reverse_role_lookup = {role_id: role_code for role_code, role_id in role_lookup.items()}
    observed_role_counts = (
        user_roles_backfill["role_id"].map(reverse_role_lookup).value_counts().sort_index()
    )
    for role_code in sorted(EXPECTED_ROLE_CODES):
        role_count_lines.append(
            f"    SUM(CASE WHEN r.role_code = '{role_code}' THEN 1 ELSE 0 END) AS {role_code}_count"
        )

    role_counts_sql = ",\n".join(role_count_lines)

    return f"""-- Validation queries for web authentication backfill imports.
-- Expected generated user_logins rows: {expected_user_logins}
-- Expected generated user_roles rows: {expected_user_roles}

SELECT COUNT(*) AS actual_user_logins_count, {expected_user_logins} AS expected_user_logins_count
FROM user_logins;

SELECT COUNT(*) AS actual_user_roles_count, {expected_user_roles} AS expected_user_roles_count
FROM user_roles;

SELECT email, COUNT(*) AS duplicate_count
FROM user_logins
GROUP BY email
HAVING COUNT(*) > 1;

SELECT username, COUNT(*) AS duplicate_count
FROM user_logins
GROUP BY username
HAVING COUNT(*) > 1;

SELECT COUNT(*) AS username_email_mismatch_count
FROM user_logins
WHERE username <> email;

SELECT ur.user_role_id, ur.user_id, ur.role_id
FROM user_roles ur
LEFT JOIN user_logins ul ON ul.user_id = ur.user_id
LEFT JOIN roles r ON r.role_id = ur.role_id
WHERE ul.user_id IS NULL OR r.role_id IS NULL;

SELECT
{role_counts_sql}
FROM user_roles ur
JOIN roles r ON r.role_id = ur.role_id;

SELECT
    r.role_code,
    COUNT(*) AS assignment_count
FROM user_roles ur
JOIN roles r ON r.role_id = ur.role_id
GROUP BY r.role_code
ORDER BY r.role_code;
"""


def write_output_artifacts(
    config: BackfillConfig,
    user_logins_backfill: pd.DataFrame,
    user_roles_backfill: pd.DataFrame,
    customer_user_map: pd.DataFrame,
    employee_user_map: pd.DataFrame,
    validation_summary: pd.DataFrame,
    import_validation_queries_sql: str,
) -> dict[str, Path]:
    config.output_dir.mkdir(parents=True, exist_ok=True)

    output_paths = {
        "user_logins_backfill": config.output_dir / "user_logins_backfill.csv",
        "user_roles_backfill": config.output_dir / "user_roles_backfill.csv",
        "customer_user_id_backfill": config.output_dir / "customer_user_id_backfill.csv",
        "employee_user_id_backfill": config.output_dir / "employee_user_id_backfill.csv",
        "backfill_validation_summary": config.output_dir / "backfill_validation_summary.csv",
        "import_validation_queries": config.output_dir / "import_validation_queries.sql",
    }

    user_logins_backfill.to_csv(
        output_paths["user_logins_backfill"],
        sep=";",
        index=False,
        quoting=csv.QUOTE_NONNUMERIC,
    )
    user_roles_backfill.to_csv(
        output_paths["user_roles_backfill"],
        sep=";",
        index=False,
        quoting=csv.QUOTE_NONNUMERIC,
    )
    customer_user_map.to_csv(output_paths["customer_user_id_backfill"], index=False)
    employee_user_map.to_csv(output_paths["employee_user_id_backfill"], index=False)
    validation_summary.to_csv(output_paths["backfill_validation_summary"], index=False)
    output_paths["import_validation_queries"].write_text(
        import_validation_queries_sql,
        encoding="utf-8",
    )

    return output_paths


def run_backfill(config: BackfillConfig | None = None) -> dict[str, Any]:
    config = config or BackfillConfig()
    tables = load_input_tables(config)

    require_columns(tables["user_logins_export"], ["user_id", "username", "password_hash", "email", "is_active", "first_name", "last_name"], "user_logins.csv")
    require_columns(tables["user_roles_export"], ["user_role_id", "role_id", "user_id"], "user_roles.csv")

    schema_report = inspect_detected_schemas(tables, config)
    email_validation_frame = validate_source_email_uniqueness(tables, config)

    customer_login_rows, customer_user_map = generate_customer_login_rows(tables)
    employee_login_rows, employee_user_map, warnings = generate_employee_login_rows(
        tables,
        customer_count=len(customer_login_rows),
    )
    employee_user_map = employee_user_map.merge(
        _prepare_employee_frame(tables["employee"], len(customer_login_rows))[["employee_id", "department_id", "email", "user_id"]],
        on=["employee_id", "user_id"],
        how="left",
        validate="one_to_one",
    )

    user_logins_backfill = combine_and_validate_user_logins(
        list(tables["user_logins_export"].columns),
        customer_login_rows,
        employee_login_rows,
    )
    role_lookup = resolve_role_ids(tables)
    user_roles_backfill = generate_user_role_rows(
        tables=tables,
        role_lookup=role_lookup,
        customer_user_map=customer_user_map,
        employee_user_map=employee_user_map,
        config=config,
        user_roles_export_columns=list(tables["user_roles_export"].columns),
    )

    customer_mapping_frame, employee_mapping_frame = generate_mapping_frames(
        customer_user_map,
        employee_user_map,
    )
    import_validation_queries_sql = generate_import_validation_queries_sql(
        user_logins_backfill=user_logins_backfill,
        user_roles_backfill=user_roles_backfill,
        role_lookup=role_lookup,
    )

    provisional_output_paths = {
        "user_logins_backfill": config.output_dir / "user_logins_backfill.csv",
        "user_roles_backfill": config.output_dir / "user_roles_backfill.csv",
        "customer_user_id_backfill": config.output_dir / "customer_user_id_backfill.csv",
        "employee_user_id_backfill": config.output_dir / "employee_user_id_backfill.csv",
        "backfill_validation_summary": config.output_dir / "backfill_validation_summary.csv",
        "import_validation_queries": config.output_dir / "import_validation_queries.sql",
    }

    validation_summary = generate_validation_summary(
        tables=tables,
        email_validation_frame=email_validation_frame,
        user_logins_backfill=user_logins_backfill,
        user_roles_backfill=user_roles_backfill,
        customer_user_map=customer_mapping_frame,
        employee_user_map=employee_mapping_frame,
        role_lookup=role_lookup,
        warnings=warnings,
        output_paths=provisional_output_paths,
    )

    output_paths = write_output_artifacts(
        config=config,
        user_logins_backfill=user_logins_backfill,
        user_roles_backfill=user_roles_backfill,
        customer_user_map=customer_mapping_frame,
        employee_user_map=employee_mapping_frame,
        validation_summary=validation_summary,
        import_validation_queries_sql=import_validation_queries_sql,
    )

    return {
        "tables": tables,
        "schema_report": schema_report,
        "email_validation": email_validation_frame,
        "user_logins_backfill": user_logins_backfill,
        "user_roles_backfill": user_roles_backfill,
        "customer_user_map": customer_mapping_frame,
        "employee_user_map": employee_mapping_frame,
        "role_lookup": role_lookup,
        "validation_summary": validation_summary,
        "warnings": warnings,
        "output_paths": output_paths,
        "import_validation_queries_sql": import_validation_queries_sql,
    }


def print_final_summary(result: dict[str, Any]) -> None:
    summary = result["validation_summary"].set_index("metric")["value"]
    output_paths = result["output_paths"]
    print(f"customers loaded: {summary['customers_loaded']}")
    print(f"employees loaded: {summary['employees_loaded']}")
    print(f"generated user logins: {summary['generated_user_logins']}")
    print(f"generated user role assignments: {summary['generated_user_role_assignments']}")
    print(f"Customer role assignments: {summary['role_assignments_Customer']}")
    print(f"Employee role assignments: {summary['role_assignments_Employee']}")
    print(f"DepartmentManager role assignments: {summary['role_assignments_DepartmentManager']}")
    print(f"FacilityManager role assignments: {summary['role_assignments_FacilityManager']}")
    print(f"ReportAnalyst role assignments: {summary['role_assignments_ReportAnalyst']}")
    print(f"duplicate email count: {summary['duplicate_email_count']}")
    print(f"username/email mismatch count: {summary['username_email_mismatch_count']}")
    for label, path in output_paths.items():
        print(f"{label}: {path.resolve()}")


def main() -> None:
    result = run_backfill()
    print_final_summary(result)


if __name__ == "__main__":
    main()
