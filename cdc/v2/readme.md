# ORACLE_TESTx: table-driven Oracle → Snowflake batch loads

| | |
|---|---|
| Source | Oracle database, connection from `#{oracle.server}`, `#{oracle.port}`, `#{oracle.service}`, login `#{oracle.user}` / `#{oracle.password}` |
| Control tables | `#{sf.control_database}.#{sf.control_schema}.FLOW_CONTROL` (what to load) and `…FLOW_LOG` (one row per run) |
| Snowflake session | role `#{sf.role}`, warehouse `#{sf.warehouse}` |
| Target | defined per job in FLOW_CONTROL (`TARGET_DATABASE.TARGET_SCHEMA.TARGET_TABLE`) |

## What it does

The flow copies Oracle tables or query results into Snowflake. **What** to load is not configured in the flow
but in the table `FLOW_CONTROL`: one row per job. Adding, changing or disabling a load is a SQL change on that
table; the flow itself stays the same.

On every poll the flow reads the enabled jobs of the flow names in `#{flow.name}`, extracts each job from Oracle,
stages the data in Snowflake and loads it into the job's target table. Every run is logged in `FLOW_LOG` with
status, row counts, duration and error message.

```
Poll / manual trigger
  → one FlowFile per flow name in #{flow.name}
  → read enabled FLOW_CONTROL jobs → one FlowFile per job
  → claim the job (FLOW_LOG row, skip if a run is still active)
  → learn the result columns, create the target table if missing
  → extract from Oracle (gzip NDJSON parts) → upload to stage #{sf.stage}
  → wait for all parts → COPY into staging → INSERT OVERWRITE / MERGE / INSERT into the target
  → FLOW_LOG = SUCCEEDED (or FAILED with the error)
```

## Jobs (FLOW_CONTROL)

| Column | Meaning |
|---|---|
| `FLOW_NAME` | Which flow name the job belongs to; must be listed in `#{flow.name}` |
| `ENABLED` | Only `TRUE` jobs run on the schedule (NULL = off). Manual runs also run disabled jobs |
| `SOURCE_TABLE` | `OWNER.TABLE`. Optional when `SQL_QUERY` is set (e.g. joins over several tables) |
| `SQL_QUERY` | Extract query; empty = `SELECT * FROM SOURCE_TABLE` |
| `IMPORT_TYPE` | `FULL` = every row, `INCREMENTAL` = rows with `INCREMENTAL_COLUMN` ≥ the target's maximum |
| `OPERATION_TYPE` | `REPLACE` + FULL = `INSERT OVERWRITE`, `REPLACE` + INCREMENTAL = `MERGE` on the primary key, otherwise append |
| `TARGET_DATABASE/SCHEMA/TABLE` | Snowflake target; created automatically from the query's columns on the first run |
| `STALE_HOURS` | A run still open after this many hours is closed as FAILED (fallback `#{schedule.stale_hours}`) |

Example: disable a job

```sql
UPDATE <sf.control_database>.<sf.control_schema>.FLOW_CONTROL SET ENABLED = FALSE
WHERE FLOW_NAME = '<flow name>' AND TARGET_TABLE = '<target table>';
```

## Main building blocks

| Step | Processors | Purpose |
|---|---|---|
| Trigger | `Poll schedule` (every `#{schedule.poll_interval}`, primary node), `Run all jobs now (manual)`, `Run one job now (manual)` | Start a run; manual triggers set `run.force=true`. The single-job trigger uses `#{manual.job}` |
| Flow names | `ReplaceText` → `SplitText` → `ExtractText` | Split `#{flow.name}` into one FlowFile per name (`cfg.flow_name`) |
| Job list | `Get job Configuration` → `Split claimed jobs` → `Job settings to attributes` | Read the enabled jobs of the flow name, one FlowFile per job |
| Claim | `Claim jobs` (`SP_FLOW_CLAIM_JOBS`) | Validate the job, build the extract SQL (with watermark for INCREMENTAL), write the FLOW_LOG row |
| Prepare | `Read Oracle column metadata`, `Describe extract query`, `Prepare target and staging` (`SP_FLOW_PREPARE_TARGET`) | Column types and primary key, create the target and staging table if needed |
| Extract | `Extract from Oracle` → `Name extract file` → `Upload to stage` (+ `Retry upload`) | gzip NDJSON parts of `#{extract.rows_per_file}` rows, fetched in batches of `#{extract.fetch_size}` → `@<target schema>.#{sf.stage}/<flow>/<run_id>/` |
| Load | `Drop file content` → `Multiple files?` → `Wait for all files` → `Apply to target` (`SP_FLOW_APPLY_RUN`) | After the last part: typed COPY, then INSERT OVERWRITE / MERGE / INSERT, clean up stage and staging |
| Errors | `Log failure` (`SP_FLOW_FAIL_RUN`) | Every failure path: FLOW_LOG = FAILED with the error, clean up |

The four `SP_FLOW_*` procedures are Python (Snowpark) code embedded in the processors. A version as permanent
stored procedures is prepared but not deployed (`ORACLE_TEST/generate_procedures.py`).

## Parameters

| Parameter | Purpose |
|---|---|
| `flow.name` | Comma-separated list of flow names (FLOW_CONTROL.FLOW_NAME) handled by this process group |
| `schedule.poll_interval` | How often the scheduled run starts (all enabled jobs of all flow names) |
| `schedule.stale_hours` | Default number of hours after which an unfinished run is closed as FAILED |
| `manual.job` | Job (FLOW_CONTROL ID or target table) for `Run one job now (manual)` |
| `extract.fetch_size` | JDBC fetch size for the Oracle extract |
| `extract.rows_per_file` | Rows per staged extract file |
| `oracle.server` | Oracle host name |
| `oracle.port` | Oracle listener port |
| `oracle.service` | Oracle service / PDB name |
| `oracle.user` | Oracle login user |
| `oracle.password` | Oracle password (sensitive) |
| `oracle.driver_class` | JDBC driver class |
| `oracle.jdbc_driver` | Uploaded Oracle JDBC driver JAR |
| `sf.role` | Snowflake role of the flow's connection |
| `sf.warehouse` | Snowflake warehouse for all flow SQL |
| `sf.control_database` | Database of FLOW_CONTROL and FLOW_LOG |
| `sf.control_schema` | Schema of FLOW_CONTROL and FLOW_LOG |
| `sf.stage` | Name of the landing stage, created in each target schema |

## Operate

- **Start / stop:** start or stop the process group in the Openflow canvas. Scheduled loads need `Poll schedule`
  and the processors after it running.
- **Run now:** `Run all jobs now (manual)` or `Run one job now (manual)` → right-click → *Run Once*.
- **Monitor:**
  ```sql
  SELECT FLOW_NAME, TARGET_TABLE, STATUS, SOURCE_RECORD_COUNT, TARGET_RECORD_COUNT,
         START_TIME, DURATION, ERROR_MESSAGE
  FROM <sf.control_database>.<sf.control_schema>.FLOW_LOG
  ORDER BY START_TIME DESC LIMIT 50;
  ```
  Failures in the claim step itself are not in FLOW_LOG: they collect in the funnel after `Claim jobs`
  (see Openflow bulletins).


