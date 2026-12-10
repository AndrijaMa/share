-- EXECUTE AS CALLER keeps today's behaviour: the anonymous procedures run with the runtime's role
-- (OPENFLOW_ADMIN), which owns access to FLOW_CONTROL/FLOW_LOG and the target schemas.

USE ROLE OPENFLOW_ADMIN;
USE WAREHOUSE MYWH;

-- ============================================================
-- Part 1: procedures
-- ============================================================

-- Claim jobs
CREATE OR REPLACE PROCEDURE DEMODB.FLOWS.SP_FLOW_CLAIM_JOBS(RUN_ID VARCHAR, JOB_ID VARCHAR, FLOW_NAME VARCHAR, FORCE_RUN VARCHAR, INCREMENTAL_COLUMN VARCHAR, STALE_HOURS VARCHAR)
RETURNS TABLE (
    "run_id" VARCHAR, "flow_name" VARCHAR, "source_table" VARCHAR, "import_type" VARCHAR,
    "operation_type" VARCHAR, "target_database" VARCHAR, "target_schema" VARCHAR, "target_table" VARCHAR,
    "incremental_column" VARCHAR, "watermark" VARCHAR, "extract_sql" VARCHAR, "metadata_sql" VARCHAR,
    "stage_prefix" VARCHAR, "reason" VARCHAR, "id" VARCHAR,
    "fc_incremental_column" VARCHAR, "fc_stale_hours" VARCHAR, "fc_max_retries" VARCHAR,
    "claimed" VARCHAR)
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'run'
COMMENT = 'Openflow ORACLE_TESTx: called by processor "Claim jobs". [openflow]'
EXECUTE AS CALLER
AS
$$
import re

from snowflake.snowpark.types import StringType, StructField, StructType

CTRL = "DEMODB.FLOWS"
IDENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_$]*$")
ACTIVE = ("CLAIMED", "EXTRACTING", "LOADING")
OUT_COLS = ["run_id", "flow_name", "source_table", "import_type", "operation_type", "target_database",
            "target_schema", "target_table", "incremental_column", "watermark", "extract_sql",
            "metadata_sql", "stage_prefix", "reason", "id",
            "fc_incremental_column", "fc_stale_hours", "fc_max_retries", "claimed"]


def ident(v, what):
    v = (v or "").strip().upper()
    if not IDENT.match(v):
        raise ValueError(f"{what} {v!r} is not a plain identifier")
    return v


def run(session, run_id, job_id, flow_name, force_run, incremental_column, stale_hours):
    schema = StructType([StructField(c, StringType()) for c in OUT_COLS])

    def row(j, reason, claimed, **v):
        # Always one row per call: claimed = "true" -> extract, "false" -> skipped/failed (reason says why).
        j = j or {}
        return session.create_dataframe([[
            run_id, j.get("FLOW_NAME") or flow_name, j.get("SOURCE_TABLE"), v.get("import_type"),
            v.get("operation_type"), v.get("tdb"), v.get("tsch"), v.get("ttab"), v.get("inc_col"),
            v.get("watermark"), v.get("extract_sql"), v.get("metadata_sql"), v.get("stage_prefix"), reason,
            str(j.get("ID") or job_id or ""), str(j.get("INCREMENTAL_COLUMN") or ""),
            str(j.get("STALE_HOURS") or ""), str(j.get("MAX_RETRIES") or ""), claimed]], schema=schema)

    jobs = session.sql(
        f"SELECT * FROM {CTRL}.FLOW_CONTROL WHERE FLOW_NAME = ? AND ID = ?",
        params=[flow_name, job_id]).collect()
    if not jobs:
        return row(None, f"skipped: no FLOW_CONTROL row for flow {flow_name} and ID {job_id}", "false")
    j = jobs[0].as_dict()

    # Per-job settings from FLOW_CONTROL win, the flow-wide values passed in are the fallback.
    force = str(force_run).strip().lower() in ("true", "1", "yes", "y")
    stale = str(j.get("STALE_HOURS") or stale_hours or "6").strip()

    # Runs of this job that never finished (flow stopped, FlowFile lost) are closed after STALE_HOURS.
    session.sql(
        f"UPDATE {CTRL}.FLOW_LOG SET STATUS = 'FAILED', END_TIME = SYSDATE(), JOB_COMPLETED = FALSE, "
        "ERROR_MESSAGE = 'Run did not finish within ' || ? || ' hours (stale, last status ' || STATUS || ')' "
        "WHERE FC_ID = ? AND STATUS IN ('CLAIMED', 'EXTRACTING', 'LOADING') "
        "AND START_TIME < DATEADD(hour, -TRY_TO_NUMBER(?), SYSDATE())",
        params=[stale, j["ID"], stale]).collect()

    # Never two runs of the same job at once, also not for a manual run.
    active = session.sql(
        f"SELECT MAX(RUN_ID) AS R FROM {CTRL}.FLOW_LOG WHERE FC_ID = ? AND STATUS IN {ACTIVE}",
        params=[j["ID"]]).collect()[0]["R"]
    if active:
        return row(j, f"skipped: run {active} of this job is still active", "false")

    # Re-checked at claim time: a job disabled after the poll read FLOW_CONTROL is skipped too.
    if j.get("ENABLED") is not True and not force:
        return row(j, "skipped: ENABLED is not TRUE in FLOW_CONTROL", "false")

    # No schedule in FLOW_CONTROL: the processor schedule decides when a job runs.
    reason = "manual run" if force else "processor schedule"

    v = {}
    error = None
    try:
        if (j.get("DATABASE_TYPE") or "").upper() != "ORACLE":
            raise ValueError(f"DATABASE_TYPE {j.get('DATABASE_TYPE')!r} is not handled by this flow")
        src_table = (j.get("SOURCE_TABLE") or "").strip()
        query = (j.get("SQL_QUERY") or "").strip().rstrip(";").strip()
        # SOURCE_TABLE is optional when SQL_QUERY is set (joins read several tables): then the
        # column types come from the query result only and there is no source primary key.
        if not src_table and not query:
            raise ValueError("SOURCE_TABLE or SQL_QUERY must be set")
        owner = table = None
        if src_table:
            if src_table.count(".") != 1:
                raise ValueError(f"SOURCE_TABLE {src_table!r} must be OWNER.TABLE")
            owner, table = (ident(p, "SOURCE_TABLE part") for p in src_table.split("."))
        tdb, tsch, ttab = (ident(j.get(c), c) for c in ("TARGET_DATABASE", "TARGET_SCHEMA", "TARGET_TABLE"))
        inc_col = ident(j.get("INCREMENTAL_COLUMN") or incremental_column or "UPDATED_AT", "INCREMENTAL_COLUMN")
        import_type = (j.get("IMPORT_TYPE") or "FULL").strip().upper()
        if import_type not in ("FULL", "INCREMENTAL"):
            raise ValueError(f"IMPORT_TYPE {import_type!r} must be FULL or INCREMENTAL")

        # Extract query: FLOW_CONTROL.SQL_QUERY, else the whole source table.
        base_sql = query or f"SELECT * FROM {owner}.{table}"
        watermark = ""
        extract_sql = base_sql
        if import_type == "INCREMENTAL":
            has_col = session.sql(
                f"SELECT COUNT(*) AS N FROM {tdb}.INFORMATION_SCHEMA.COLUMNS "
                "WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ? AND COLUMN_NAME = ?",
                params=[tsch, ttab, inc_col]).collect()[0]["N"]
            if has_col:
                watermark = session.sql(
                    f"SELECT TO_VARCHAR(MAX(\"{inc_col}\"), 'YYYY-MM-DD HH24:MI:SS.FF6') AS W "
                    f"FROM {tdb}.{tsch}.{ttab}").collect()[0]["W"] or ""
            if watermark:
                # >= re-reads rows sharing the last timestamp; the MERGE makes that idempotent.
                extract_sql = (f"SELECT * FROM ({base_sql}) q WHERE q.{inc_col} >= "
                               f"TO_TIMESTAMP('{watermark}', 'YYYY-MM-DD HH24:MI:SS.FF6')")

        # Oracle metadata query: column types, primary key and source row count in one round trip.
        # Query-only jobs return one row with just SRC_COUNT (column fields NULL).
        metadata_sql = (
            "SELECT CAST(NULL AS NUMBER) AS COLUMN_ID, CAST(NULL AS VARCHAR2(128)) AS COLUMN_NAME, "
            "CAST(NULL AS VARCHAR2(128)) AS DATA_TYPE, CAST(NULL AS NUMBER) AS DATA_PRECISION, "
            "CAST(NULL AS NUMBER) AS DATA_SCALE, CAST(NULL AS NUMBER) AS CHAR_LENGTH, "
            "CAST(NULL AS VARCHAR2(1)) AS NULLABLE, CAST(NULL AS NUMBER) AS PK_POSITION, c.SRC_COUNT "
            f"FROM (SELECT COUNT(*) AS SRC_COUNT FROM ({extract_sql})) c") if not owner else (
            f"WITH c AS (SELECT COUNT(*) AS SRC_COUNT FROM ({extract_sql})), "
            f"pk AS (SELECT cc.COLUMN_NAME, cc.POSITION FROM ALL_CONSTRAINTS k JOIN ALL_CONS_COLUMNS cc "
            f"ON cc.OWNER = k.OWNER AND cc.CONSTRAINT_NAME = k.CONSTRAINT_NAME "
            f"WHERE k.OWNER = '{owner}' AND k.TABLE_NAME = '{table}' AND k.CONSTRAINT_TYPE = 'P') "
            f"SELECT t.COLUMN_ID, t.COLUMN_NAME, t.DATA_TYPE, t.DATA_PRECISION, t.DATA_SCALE, t.CHAR_LENGTH, "
            f"t.NULLABLE, pk.POSITION AS PK_POSITION, c.SRC_COUNT "
            f"FROM ALL_TAB_COLUMNS t CROSS JOIN c LEFT JOIN pk ON pk.COLUMN_NAME = t.COLUMN_NAME "
            f"WHERE t.OWNER = '{owner}' AND t.TABLE_NAME = '{table}' ORDER BY t.COLUMN_ID")

        v = dict(import_type=import_type, operation_type=(j.get("OPERATION_TYPE") or "APPEND").strip().upper(),
                 tdb=tdb, tsch=tsch, ttab=ttab, inc_col=inc_col, watermark=watermark, extract_sql=extract_sql,
                 metadata_sql=metadata_sql, stage_prefix=f"{j['FLOW_NAME']}/{run_id}/")
    except Exception as e:  # logged as a FAILED run, returned with claimed = false
        error = str(e)[:4000]

    session.sql(
        f"INSERT INTO {CTRL}.FLOW_LOG (RUN_ID, SOURCE_APPLICATION, FLOW_NAME, DATABASE_TYPE, IMPORT_TYPE, "
        "SOURCE_TABLE, TARGET_DATABASE, TARGET_SCHEMA, TARGET_TABLE, JOB_STARTED, START_TIME, JOB_COMPLETED, "
        "END_TIME, STATUS, ERROR_MESSAGE, FC_ID) "
        "SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, TRUE, SYSDATE(), FALSE, "
        "IFF(? = 'FAILED', SYSDATE(), NULL), ?, NULLIF(?, ''), ?",
        params=[run_id, j.get("SOURCE_APPLICATION") or "", j["FLOW_NAME"], j.get("DATABASE_TYPE") or "",
                j.get("IMPORT_TYPE") or "", j.get("SOURCE_TABLE") or "", j.get("TARGET_DATABASE") or "",
                j.get("TARGET_SCHEMA") or "", j.get("TARGET_TABLE") or "",
                "FAILED" if error else "CLAIMED", "FAILED" if error else "CLAIMED", error or "",
                j["ID"] or ""]).collect()
    if error:
        return row(j, f"failed: {error}", "false")
    return row(j, reason, "true", **v)
$$;

-- Prepare target and staging
CREATE OR REPLACE PROCEDURE DEMODB.FLOWS.SP_FLOW_PREPARE_TARGET("RUN_ID" VARCHAR, "COLUMNS_JSON" VARCHAR, "RESULT_SCHEMA" VARCHAR)
RETURNS TABLE ("run_id" VARCHAR, "pk_columns" VARCHAR, "source_count" VARCHAR, "column_count" VARCHAR, "target_created" VARCHAR, "staging_table" VARCHAR)
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'run'
COMMENT = 'Openflow ORACLE_TESTx: called by processor "Prepare target and staging". [openflow]'
EXECUTE AS CALLER
AS
$$
import json
import re

from snowflake.snowpark.types import StringType, StructField, StructType

IDENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_$#]*$")
STAGE = "FLOW_STAGE"  # created in the target schema, must match the Stage property of 'Upload to stage'


def num(v):
    return int(float(v)) if v not in (None, "") else None


def sf_type(c, is_pk):
    t = (c.get("DATA_TYPE") or "").upper()
    p, s, n = num(c.get("DATA_PRECISION")), num(c.get("DATA_SCALE")), num(c.get("CHAR_LENGTH"))
    if t == "NUMBER":
        if p is None:  # unconstrained NUMBER: keys as integers, everything else keeps 10 decimals
            return "NUMBER(38,0)" if (is_pk or s == 0) else "NUMBER(38,10)"
        return f"NUMBER({min(p, 38)},{s or 0})"
    if t in ("FLOAT", "BINARY_FLOAT", "BINARY_DOUBLE"):
        return "FLOAT"
    if t in ("VARCHAR2", "NVARCHAR2", "CHAR", "NCHAR", "VARCHAR"):
        return f"VARCHAR({n})" if n else "VARCHAR"
    if t in ("CLOB", "NCLOB", "LONG", "ROWID", "UROWID", "XMLTYPE"):
        return "VARCHAR"
    if t == "DATE":  # Oracle DATE carries a time of day
        return "TIMESTAMP_NTZ(0)"
    m = re.match(r"TIMESTAMP\((\d)\)( WITH (LOCAL )?TIME ZONE)?", t)
    if m:
        kind = "TIMESTAMP_NTZ" if not m.group(2) else ("TIMESTAMP_LTZ" if m.group(3) else "TIMESTAMP_TZ")
        return f"{kind}({m.group(1)})"
    if t in ("RAW", "LONG RAW", "BLOB"):
        return "BINARY"
    return "VARCHAR"


def avro_sf_type(t):
    """Snowflake type for a column that is not a plain source column (renamed/computed), from its Avro type."""
    if isinstance(t, list):  # nullable union ["null", X]
        t = next((x for x in t if x != "null"), "string")
    if isinstance(t, dict):
        lt = t.get("logicalType")
        if lt == "decimal":
            p, s = min(int(t.get("precision") or 38), 38), int(t.get("scale") or 0)
            return f"NUMBER({p},{min(max(s, 0), p)})"
        if lt in ("timestamp-millis", "timestamp-micros", "local-timestamp-millis", "local-timestamp-micros"):
            return "TIMESTAMP_NTZ(6)"
        if lt == "date":
            return "TIMESTAMP_NTZ(0)"  # Oracle DATE carries a time, extract writes epoch ms like DATE columns
        if lt in ("time-millis", "time-micros"):
            return "TIME"
        t = t.get("type")
    return {"string": "VARCHAR", "int": "NUMBER(38,0)", "long": "NUMBER(38,0)", "float": "FLOAT",
            "double": "FLOAT", "boolean": "BOOLEAN", "bytes": "BINARY"}.get(t, "VARCHAR")


def result_columns(result_schema):
    """[(NAME, avro type)] of the extract query's result set, [] if the flow passed no schema."""
    if not (result_schema or "").strip():
        return []
    fields = json.loads(result_schema).get("fields") or []
    out = [(f["name"].upper(), f["type"]) for f in fields]
    for n, _ in out:
        if not IDENT.match(n):
            raise ValueError(f"Unsupported column name {n!r} in the query result (alias it in SQL_QUERY)")
    if len({n for n, _ in out}) != len(out):
        raise ValueError("SQL_QUERY returns duplicate column names (alias them)")
    return out


def run(session, run_id, columns_json, result_schema):
    rows = session.sql(
        "SELECT FLOW_NAME, TARGET_DATABASE, TARGET_SCHEMA, TARGET_TABLE, SOURCE_TABLE "
        "FROM DEMODB.FLOWS.FLOW_LOG WHERE RUN_ID = ?", params=[run_id]).collect()
    if not rows:
        raise ValueError(f"Unknown RUN_ID {run.id}")
    r = rows[0]
    try:
        raw = [{k.upper(): v for k, v in c.items()} for c in json.loads(columns_json or "[]")]
        # Query-only jobs (no SOURCE_TABLE) send one row with only SRC_COUNT: no source columns.
        cols = [c for c in raw if c.get("COLUMN_NAME")]
        if not cols and r["SOURCE_TABLE"]:
            raise ValueError(f"Oracle returned no columns for {r['SOURCE_TABLE']} (table missing or no SELECT grant)")
        for c in cols:
            if not IDENT.match(c["COLUMN_NAME"] or ""):
                raise ValueError(f"Unsupported Oracle column name {c['COLUMN_NAME']!r}")
        cols.sort(key=lambda c: num(c["COLUMN_ID"]))
        src_pk = [c["COLUMN_NAME"] for c in sorted((c for c in cols if c.get("PK_POSITION") not in (None, "")),
                                                     key=lambda c: num(c["PK_POSITION"]))]
        src = {c["COLUMN_NAME"].upper(): c for c in cols}
        res = result_columns(result_schema)
        if not res and not cols:
            raise ValueError("The extract query returned no result schema and there is no SOURCE_TABLE")
        if not res:  # no result schema: assume the query returns the source table's columns
            res = [(c["COLUMN_NAME"].upper(), None) for c in cols]
        res_names = [n for n, _ in res]
        # Source NOT NULL only holds if the query returns the table's rows unchanged column-for-column,
        # a column list, alias or expression keeps the source type of same-named columns but is nullable.
        same_shape = res_names == [c["COLUMN_NAME"].upper() for c in cols]
        # The PK only identifies rows (MERGE key) if every PK column is in the result.
        pk = src_pk if src_pk and all(p.upper() in res_names for p in src_pk) else []
        src_count = str(num(raw[0].get("SRC_COUNT"))) if raw and raw[0].get("SRC_COUNT") not in (None, "") else ""
        target = f"{r['TARGET_DATABASE']}.{r['TARGET_SCHEMA']}.{r['TARGET_TABLE']}"
        stg = f"DEMODB.FLOWS.\"STG_{r['FLOW_NAME']}_{r['TARGET_TABLE']}\""

        exists = session.sql(
            f"SELECT COUNT(*) AS N FROM {r['TARGET_DATABASE']}.INFORMATION_SCHEMA.TABLES "
            "WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?",
            params=[r["TARGET_SCHEMA"], r["TARGET_TABLE"]]).collect()[0]["N"]
        if not exists:
            defs = []
            for n, avro_t in res:
                c = src.get(n)
                if c is not None:
                    d = f"\"{n}\" {sf_type(c, c['COLUMN_NAME'] in pk)}"
                    if same_shape and c.get("NULLABLE") == "N":
                        d += " NOT NULL"
                else:
                    d = f"\"{n}\" {avro_sf_type(avro_t)}"
                defs.append(d)
            ddl = ",\n  ".join(defs)
            if pk:
                ddl += ",\n  PRIMARY KEY (" + ", ".join(f'"{c}"' for c in pk) + ")"
            comment = f"Loaded by Openflow flow {r['FLOW_NAME']} from Oracle {r['SOURCE_TABLE'] or 'SQL_QUERY'}. [openflow]"
            session.sql(f"CREATE TABLE IF NOT EXISTS {target} (\n  {ddl}\n) "
                        f"COMMENT = '{comment}'").collect()
        session.sql(
            f"CREATE STAGE IF NOT EXISTS {r['TARGET_DATABASE']}.{r['TARGET_SCHEMA']}.{STAGE} "
            "ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE') COMMENT = 'Landing area for Openflow batch extracts: "
            "<FLOW_NAME>/<RUN_ID>/*.json.gz, removed after each run. [openflow]'").collect()
        # Staging is private to this flow/job (one run at a time per job), recreated every run.
        session.sql(f"CREATE OR REPLACE TRANSIENT TABLE {stg} LIKE {target}").collect()
        session.sql(
            "UPDATE DEMODB.FLOWS.FLOW_LOG SET STATUS = 'EXTRACTING', SOURCE_RECORD_COUNT = NULLIF(?, '') "
            "WHERE RUN_ID = ?", params=[src_count, run_id]).collect()
        names = ["run_id", "pk_columns", "source_count", "column_count", "target_created", "staging_table"]
        return session.create_dataframe(
            [[run_id, ",".join(pk), src_count, str(len(res)), "false" if exists else "true", stg]],
            schema=StructType([StructField(c, StringType()) for c in names]))
    except Exception as e:
        session.sql(
            "UPDATE DEMODB.FLOWS.FLOW_LOG SET STATUS = 'FAILED', END_TIME = SYSDATE(), "
            "JOB_COMPLETED = FALSE, ERROR_MESSAGE = ? WHERE RUN_ID = ?",
            params=[f"PREPARE: {e}"[:4000], run_id]).collect()
        raise
$$;

-- Apply to target
CREATE OR REPLACE PROCEDURE DEMODB.FLOWS.SP_FLOW_APPLY_RUN("RUN_ID" VARCHAR, "OPERATION_TYPE" VARCHAR, "PK_COLUMNS" VARCHAR, "INCREMENTAL_COLUMN" VARCHAR)
RETURNS TABLE ("run_id" VARCHAR, "status" VARCHAR, "rows_loaded" VARCHAR, "rows_written" VARCHAR, "message" VARCHAR)
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'run'
COMMENT = 'Openflow ORACLE_TESTx: called by processor "Apply to target". [openflow]'
EXECUTE AS CALLER
AS
$$
import re

from snowflake.snowpark.types import StringType, StructField, StructType

IDENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_$#]*$")
STAGE = "FLOW_STAGE"  # in the target schema, see SP_FLOW_PREPARE_TARGET
CTRL = "DEMODB.FLOWS"


def run(session, run_id, operation_type, pk_columns, incremental_column):
    rows = session.sql(
        "SELECT FLOW_NAME, IMPORT_TYPE, TARGET_DATABASE, TARGET_SCHEMA, TARGET_TABLE, SOURCE_RECORD_COUNT, STATUS "
        f"FROM {CTRL}.FLOW_LOG WHERE RUN_ID = ?", params=[run_id]).collect()
    if not rows:
        raise ValueError(f"Unknown RUN_ID {run_id}")
    r = rows[0]
    if r["STATUS"] != "EXTRACTING":
        raise ValueError(f"Run {run_id} is in status {r['STATUS']}, expected EXTRACTING")
    target = f"{r['TARGET_DATABASE']}.{r['TARGET_SCHEMA']}.{r['TARGET_TABLE']}"
    stg = f"{CTRL}.\"STG_{r['FLOW_NAME']}_{r['TARGET_TABLE']}\""
    stage_path = f"@{r['TARGET_DATABASE']}.{r['TARGET_SCHEMA']}.{STAGE}/{r['FLOW_NAME']}/{run_id}/"
    op = (operation_type or "APPEND").strip().upper()
    imp = (r["IMPORT_TYPE"] or "FULL").strip().upper()
    try:
        session.sql(f"UPDATE {CTRL}.FLOW_LOG SET STATUS = 'LOADING' WHERE RUN_ID = ?", params=[run_id]).collect()
        meta = session.sql(
            f"SELECT COLUMN_NAME, DATA_TYPE, DATETIME_PRECISION FROM {r['TARGET_DATABASE']}.INFORMATION_SCHEMA.COLUMNS "
            "WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ? ORDER BY ORDINAL_POSITION",
            params=[r["TARGET_SCHEMA"], r["TARGET_TABLE"]]).collect()
        cols = [m["COLUMN_NAME"] for m in meta]
        col_list = ", ".join(f'"{c}"' for c in cols)

        # Typed COPY transformation. JDBC hands Oracle TIMESTAMPs over with nanosecond noise
        # (.453641 -> .453640995) and Oracle DATEs as epoch milliseconds; a plain cast truncates the first
        # and only auto-detects the second. Round to the column precision and convert epoch ms explicitly.
        exprs = []
        for m in meta:
            v = f"GET_IGNORE_CASE($1, '{m['COLUMN_NAME']}')"
            if m["DATA_TYPE"] == "TIMESTAMP_NTZ":
                p = int(m["DATETIME_PRECISION"] if m["DATETIME_PRECISION"] is not None else 9)
                half = 5 * 10 ** (8 - p) if p < 9 else 0
                s = f"{v}::VARCHAR"
                exprs.append(
                    f"IFF(REGEXP_LIKE({s}, '^-?[0-9]+$'), TO_TIMESTAMP_NTZ({s}::NUMBER, 3), "
                    f"DATEADD(nanosecond, {half}, TO_TIMESTAMP_NTZ({s})))::TIMESTAMP_NTZ({p})")
            else:
                exprs.append(v)
        copy = session.sql(
            f"COPY INTO {stg} ({col_list}) FROM (SELECT {', '.join(exprs)} FROM {stage_path}) "
            "FILE_FORMAT = (TYPE = JSON) ON_ERROR = ABORT_STATEMENT").collect()
        loaded = sum(int(c.as_dict().get("rows_loaded") or 0) for c in copy)

        if op == "REPLACE" and imp == "FULL":
            res = session.sql(f"INSERT OVERWRITE INTO {target} ({col_list}) SELECT {col_list} FROM {stg}").collect()
            written = sum(int(v) for v in res[0].as_dict().values())
        elif op == "REPLACE":  # INCREMENTAL
            pk = [p.strip().upper() for p in (pk_columns or "").split(",") if p.strip()]
            if not pk or not all(IDENT.match(p) for p in pk):
                raise ValueError("INCREMENTAL + REPLACE needs the Oracle primary key, none found")
            inc = (incremental_column or "").strip().upper()
            order = f'"{inc}" DESC' if inc in cols else "1"
            on = " AND ".join(f't."{p}" = s."{p}"' for p in pk)
            upd = ", ".join(f't."{c}" = s."{c}"' for c in cols if c not in pk)
            ins_vals = ", ".join(f's."{c}"' for c in cols)
            pk_list = ", ".join(f'"{p}"' for p in pk)
            res = session.sql(
                f"MERGE INTO {target} t USING (SELECT * FROM {stg} QUALIFY ROW_NUMBER() OVER "
                f"(PARTITION BY {pk_list} ORDER BY {order}) = 1) s ON {on} "
                f"WHEN MATCHED THEN UPDATE SET {upd} "
                f"WHEN NOT MATCHED THEN INSERT ({col_list}) VALUES ({ins_vals})").collect()
            written = sum(int(v) for v in res[0].as_dict().values())  # inserted + updated
        else:
            res = session.sql(f"INSERT INTO {target} ({col_list}) SELECT {col_list} FROM {stg}").collect()
            written = sum(int(v) for v in res[0].as_dict().values())

        src = r["SOURCE_RECORD_COUNT"]
        warn = []
        if src not in (None, "") and int(src) != loaded:
            warn.append(f"Oracle count {src} before extract, {loaded} rows extracted (source changed during the run?)")
        if loaded != written:
            warn.append(f"{loaded} rows extracted, {written} rows written (duplicate keys in the extract?)")
        status = "SUCCEEDED_WITH_WARNINGS" if warn else "SUCCEEDED"
        msg = "; ".join(warn)
        session.sql(
            f"UPDATE {CTRL}.FLOW_LOG SET STATUS = ?, TARGET_RECORD_COUNT = ?, END_TIME = SYSDATE(), "
            "JOB_COMPLETED = TRUE, ERROR_MESSAGE = NULLIF(?, '') WHERE RUN_ID = ?",
            params=[status, str(written), msg, run_id]).collect()
    except Exception as e:
        session.sql(
            f"UPDATE {CTRL}.FLOW_LOG SET STATUS = 'FAILED', END_TIME = SYSDATE(), "
            "JOB_COMPLETED = FALSE, ERROR_MESSAGE = ? WHERE RUN_ID = ?",
            params=[f"APPLY ({op}/{imp}): {e}"[:4000], run_id]).collect()
        raise
    finally:
        session.sql(f"REMOVE {stage_path}").collect()
        session.sql(f"DROP TABLE IF EXISTS {stg}").collect()
    names = ["run_id", "status", "rows_loaded", "rows_written", "message"]
    return session.create_dataframe([[run_id, status, str(loaded), str(written), msg]],
                                    schema=StructType([StructField(c, StringType()) for c in names]))
$$;

-- Log failure
CREATE OR REPLACE PROCEDURE DEMODB.FLOWS.SP_FLOW_FAIL_RUN("RUN_ID" VARCHAR, "MESSAGE" VARCHAR, "FLOW_NAME" VARCHAR, "JOB_ID" VARCHAR)
RETURNS TABLE ("run_id" VARCHAR, "status" VARCHAR)
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'run'
COMMENT = 'Openflow ORACLE_TESTx: called by processor "Log failure". [openflow]'
EXECUTE AS CALLER
AS
$$
from snowflake.snowpark.types import StringType, StructField, StructType

SCHEMA = StructType([StructField("run_id", StringType()), StructField("status", StringType())])
STAGE = "FLOW_STAGE"  # in the target schema, see SP_FLOW_PREPARE_TARGET
CTRL = "DEMODB.FLOWS"


def run(session, run_id, message, flow_name, job_id):
    rows = session.sql(
        f"SELECT FLOW_NAME, TARGET_DATABASE, TARGET_SCHEMA, TARGET_TABLE, STATUS FROM {CTRL}.FLOW_LOG "
        "WHERE RUN_ID = ?", params=[run_id or ""]).collect()
    if not rows:
        # Failed before the claim wrote a FLOW_LOG row (e.g. skipped job routed on): log it from FLOW_CONTROL.
        msg = (message or "").strip() or "Flow failure before the run was claimed (see Openflow bulletins)"
        session.sql(
            f"INSERT INTO {CTRL}.FLOW_LOG (RUN_ID, SOURCE_APPLICATION, FLOW_NAME, DATABASE_TYPE, IMPORT_TYPE, "
            "SOURCE_TABLE, TARGET_DATABASE, TARGET_SCHEMA, TARGET_TABLE, JOB_STARTED, START_TIME, JOB_COMPLETED, "
            "END_TIME, STATUS, ERROR_MESSAGE, FC_ID) "
            "SELECT ?, fc.SOURCE_APPLICATION, COALESCE(fc.FLOW_NAME, ?), fc.DATABASE_TYPE, fc.IMPORT_TYPE, "
            "fc.SOURCE_TABLE, fc.TARGET_DATABASE, fc.TARGET_SCHEMA, fc.TARGET_TABLE, FALSE, SYSDATE(), FALSE, "
            "SYSDATE(), 'FAILED', ?, ? "
            f"FROM (SELECT 1) d LEFT JOIN {CTRL}.FLOW_CONTROL fc ON fc.ID = ? AND fc.FLOW_NAME = ?",
            params=[run_id or "", flow_name or "", msg[:4000], job_id or "", job_id or "", flow_name or ""]).collect()
        return session.create_dataframe([[run_id, "FAILED_UNCLAIMED"]], schema=SCHEMA)
    r = rows[0]
    msg = (message or "").strip() or f"Flow failure while {r['STATUS']} (see Openflow bulletins)"
    session.sql(
        f"UPDATE {CTRL}.FLOW_LOG SET STATUS = 'FAILED', END_TIME = COALESCE(END_TIME, SYSDATE()), "
        "JOB_COMPLETED = FALSE, ERROR_MESSAGE = COALESCE(ERROR_MESSAGE, ?) "
        "WHERE RUN_ID = ? AND STATUS NOT IN ('SUCCEEDED', 'SUCCEEDED_WITH_WARNINGS')",
        params=[msg[:4000], run_id]).collect()
    try:  # the stage does not exist yet if the run failed before SP_FLOW_PREPARE_TARGET created it
        session.sql(f"REMOVE @{r['TARGET_DATABASE']}.{r['TARGET_SCHEMA']}.{STAGE}/{r['FLOW_NAME']}/{run_id}/").collect()
    except Exception:
        pass
    session.sql(f"DROP TABLE IF EXISTS {CTRL}.\"STG_{r['FLOW_NAME']}_{r['TARGET_TABLE']}\"").collect()
    return session.create_dataframe([[run_id, "FAILED"]], schema=SCHEMA)
$$;

-- ============================================================
-- Part 2: new processor SQL (replace the whole property value)
-- ============================================================

-- Claim jobs  (processor property 'SQL Query')
CALL DEMODB.FLOWS.SP_FLOW_CLAIM_JOBS(
    '${job.run_id}',
    '${job.id}',
    '${cfg.flow_name}',
    '${run.force}',
    '${cfg.incremental_column}',
    '#{schedule.stale_hours}'
);

-- Prepare target and staging  (processor property 'SQL')
CALL DEMODB.FLOWS.SP_FLOW_PREPARE_TARGET(
    '${job.run_id}',
    '${oracle.columns:replace("'", "''")}',
    '${avro.schema:replace("'", "''")}'
);

-- Apply to target  (processor property 'SQL')
CALL DEMODB.FLOWS.SP_FLOW_APPLY_RUN(
    '${job.run_id}',
    '${job.operation_type}',
    '${job.pk_columns}',
    '${job.incremental_column}'
);

-- Log failure  (processor property 'SQL')
CALL DEMODB.FLOWS.SP_FLOW_FAIL_RUN(
    '${job.run_id}',
    '${executesql.error.message:replaceNull(""):replace("'", "''")}',
    '${cfg.flow_name}',
    '${job.id}'
);
