import os
import re
import uuid

import pandas as pd
import streamlit as st

DEFAULT_TABLE = os.getenv("FLOW_CONTROL_TABLE", "DEMODB.FLOWS.FLOW_CONTROL")
DEFAULT_LOG_TABLE = os.getenv("FLOW_LOG_TABLE", "DEMODB.FLOWS.FLOW_LOG")
LOG_COLUMNS = [
    "START_TIME", "END_TIME", "STATUS", "FLOW_NAME", "SOURCE_APPLICATION", "DATABASE_TYPE", "IMPORT_TYPE",
    "SOURCE_TABLE", "SOURCE_RECORD_COUNT", "TARGET_DATABASE", "TARGET_SCHEMA", "TARGET_TABLE",
    "TARGET_RECORD_COUNT", "DURATION", "JOB_STARTED", "JOB_COMPLETED", "ERROR_MESSAGE",
    "CREDITUNIT", "CREDITCOST", "RUN_ID", "FC_ID",
]
_IDENT = r'(?:[A-Za-z_][A-Za-z0-9_$]*|"(?:[^"]|"")+")'
TABLE_PATTERN = re.compile(rf"^{_IDENT}(?:\.{_IDENT}){{0,2}}$")
KEY = "ID"
COLUMNS = [
    "ID", "ENABLED", "DESCRIPTION", "SOURCE_APPLICATION", "FLOW_NAME", "DATABASE_TYPE",
    "IMPORT_TYPE", "OPERATION_TYPE", "INCREMENTAL_COLUMN", "TIMEZONE", "SQL_QUERY",
    "SOURCE_TABLE", "TARGET_DATABASE", "TARGET_SCHEMA", "TARGET_TABLE",
]
EDITABLE = [c for c in COLUMNS if c != KEY]
FORM_SECTIONS = {
    "General": ["SOURCE_APPLICATION", "FLOW_NAME", "DATABASE_TYPE", "IMPORT_TYPE", "OPERATION_TYPE", "TIMEZONE"],
    "Source": ["SOURCE_TABLE", "INCREMENTAL_COLUMN"],
    "Target": ["TARGET_DATABASE", "TARGET_SCHEMA", "TARGET_TABLE"],
}
MAX_CHARS = {"DESCRIPTION": 256}
IMPORT_TYPES = ["FULL", "INCREMENTAL"]

st.set_page_config(page_title="Flow Control", layout="wide")
st.title("Flow Control")

# ---------- Config ----------
with st.sidebar:
    st.header("Settings")
    TABLE = st.text_input(
        "Flow control table", value=DEFAULT_TABLE, key="cfg_table",
        help="Fully qualified name: DATABASE.SCHEMA.TABLE",
    ).strip()
    LOG_TABLE = st.text_input(
        "Flow log table", value=DEFAULT_LOG_TABLE, key="cfg_log_table",
        help="Fully qualified name: DATABASE.SCHEMA.TABLE",
    ).strip()
for name in (TABLE, LOG_TABLE):
    if not TABLE_PATTERN.match(name):
        st.error(f"Invalid table name: `{name}`. Use DATABASE.SCHEMA.TABLE.")
        st.stop()

st.caption(f"Jobs defined in `{TABLE}`. Select a job to edit it.")

conn = st.connection("snowflake", ttl=os.getenv("SNOWFLAKE_CONNECTION_TTL"))


# ---------- Data access ----------
@st.cache_data(ttl=300, show_spinner=False)
def load_jobs(table: str) -> pd.DataFrame:
    df = conn.session().sql(f"SELECT {', '.join(COLUMNS)} FROM {table} ORDER BY FLOW_NAME, TARGET_TABLE").to_pandas()
    return df[COLUMNS].astype(object).where(df[COLUMNS].notna(), None)


def reload():
    load_jobs.clear()


def update_job(original: dict, new: dict) -> int:
    """Update the row by ID, only if it is unchanged since it was loaded (optimistic locking)."""
    set_clause = ", ".join(f"{c} = ?" for c in EDITABLE)
    where_clause = " AND ".join([f"{KEY} = ?"] + [f"EQUAL_NULL({c}, ?)" for c in EDITABLE])
    params = [new[c] for c in EDITABLE] + [original[KEY]] + [original[c] for c in EDITABLE]
    result = conn.session().sql(
        f"UPDATE {TABLE} SET {set_clause} WHERE {where_clause}", params=params
    ).collect()
    return result[0][0] if result else 0


def insert_job(new: dict) -> None:
    cols = [KEY] + EDITABLE
    conn.session().sql(
        f"INSERT INTO {TABLE} ({', '.join(cols)}) SELECT {', '.join('?' for _ in cols)}",
        params=[new[c] for c in cols],
    ).collect()


def delete_job(job_id: str) -> int:
    result = conn.session().sql(f"DELETE FROM {TABLE} WHERE {KEY} = ?", params=[job_id]).collect()
    return result[0][0] if result else 0


@st.dialog("Delete job")
def delete_job_dialog(job: dict):
    st.write(f"Delete job **{job['FLOW_NAME']} → {job['TARGET_TABLE']}**?")
    st.caption(f"ID: `{job[KEY]}`. This cannot be undone.")
    confirmed = st.checkbox("I confirm I want to permanently delete this job", key=f"confirm_delete_{job[KEY]}")
    c1, c2 = st.columns(2)
    if c1.button("Delete", type="primary", icon=":material/delete:", use_container_width=True, disabled=not confirmed):
        try:
            deleted = delete_job(job[KEY])
        except Exception as e:
            st.error(f"Delete failed: {e}")
            return
        name = f"{job['FLOW_NAME']} → {job['TARGET_TABLE']}"
        st.session_state["flash"] = (
            ("success", f"Job **{name}** was deleted.") if deleted
            else ("warning", f"Job **{name}** was already deleted by someone else.")
        )
        reload()
        st.rerun()
    if c2.button("Cancel", use_container_width=True):
        st.rerun()


def job_form_fields(job: dict, prefix: str) -> dict:
    """Render the editable job fields inside a form; returns the raw widget values."""
    values = {}
    values["ENABLED"] = st.toggle("ENABLED", value=bool(job["ENABLED"]), key=f"{prefix}_ENABLED")
    values["DESCRIPTION"] = st.text_input(
        "DESCRIPTION", value=job["DESCRIPTION"] or "", max_chars=MAX_CHARS["DESCRIPTION"], key=f"{prefix}_DESCRIPTION"
    )
    for section, cols in FORM_SECTIONS.items():
        st.markdown(f"**{section}**")
        grid = st.columns(3)
        for i, col in enumerate(cols):
            if col == "IMPORT_TYPE":
                options = IMPORT_TYPES + ([job[col]] if job[col] and job[col] not in IMPORT_TYPES else [])
                values[col] = grid[i % 3].selectbox(
                    col, options, index=options.index(job[col]) if job[col] in options else 0, key=f"{prefix}_{col}"
                )
            else:
                values[col] = grid[i % 3].text_input(
                    col, value=job[col] or "", max_chars=MAX_CHARS.get(col), key=f"{prefix}_{col}"
                )
    values["SQL_QUERY"] = st.text_area(
        "SQL_QUERY", value=job["SQL_QUERY"] or "", height=250, key=f"{prefix}_SQL_QUERY",
        help="Empty = SELECT * FROM SOURCE_TABLE",
    )
    return values


def to_row(values: dict) -> dict:
    return {c: (values[c] if values[c] != "" else None) for c in EDITABLE}


@st.dialog("New job", width="large")
def new_job_dialog(existing: pd.DataFrame):
    labels = {
        r[KEY]: f"{r['FLOW_NAME'] or '?'} → {r['TARGET_TABLE'] or '?'}" + (f" — {r['DESCRIPTION']}" if r["DESCRIPTION"] else "")
        for r in existing.to_dict("records")
    }
    source_id = st.selectbox(
        "Copy from existing job", list(labels), index=None, format_func=labels.get,
        placeholder="Start from an empty job", key="new_copy_from",
    )
    matches = existing[existing[KEY] == source_id]
    if source_id and not matches.empty:
        template = matches.iloc[0].to_dict()
        st.caption("Fields are prefilled from the selected job. The copy gets a new ID and starts disabled.")
    else:
        template = {c: None for c in COLUMNS}
    template["ENABLED"] = False
    # Key widgets by the source job so switching the copy source resets the prefilled values.
    with st.form("new_job"):
        values = job_form_fields(template, f"new_{source_id or 'blank'}")
        submitted = st.form_submit_button("Create job", type="primary", icon=":material/add:")
    if not submitted:
        return
    new = to_row(values)
    missing = [c for c in ("FLOW_NAME", "SOURCE_TABLE", "TARGET_DATABASE", "TARGET_SCHEMA", "TARGET_TABLE") if not new[c]]
    if missing:
        st.error(f"Required: {', '.join(missing)}")
        return
    if new["IMPORT_TYPE"] == "INCREMENTAL" and not new["INCREMENTAL_COLUMN"]:
        st.error("INCREMENTAL import requires INCREMENTAL_COLUMN.")
        return
    new[KEY] = str(uuid.uuid4())
    try:
        insert_job(new)
    except Exception as e:
        st.error(f"Create failed: {e}")
        return
    reload()
    st.toast(f"Created job {new['FLOW_NAME']} → {new['TARGET_TABLE']}.", icon=":material/check_circle:")
    st.rerun()


# ---------- Run log ----------
@st.cache_data(ttl=60, show_spinner=False)
def load_log(table: str, limit: int) -> pd.DataFrame:
    return conn.session().sql(
        f"SELECT {', '.join(LOG_COLUMNS)} FROM {table} ORDER BY START_TIME DESC NULLS LAST LIMIT ?",
        params=[limit],
    ).to_pandas()


def render_log():
    l1, l2 = st.columns([1, 5])
    l1.button("Reload log", icon=":material/refresh:", on_click=load_log.clear, key="reload_log")
    limit = l2.select_slider("Latest runs", options=[100, 500, 1000, 5000], value=500, key="log_limit")
    with st.spinner("Loading run log..."):
        try:
            log = load_log(LOG_TABLE, limit)
        except Exception as e:
            st.error(f"Could not load `{LOG_TABLE}`: {e}")
            return

    g1, g2, g3 = st.columns(3)
    log_status = g1.multiselect("Status", sorted(log["STATUS"].dropna().unique()), key="log_f_status")
    log_flows = g2.multiselect("Flow name", sorted(log["FLOW_NAME"].dropna().unique()), key="log_f_flow")
    log_tables = g3.multiselect("Target table", sorted(log["TARGET_TABLE"].dropna().unique()), key="log_f_target")
    if log_status:
        log = log[log["STATUS"].isin(log_status)]
    if log_flows:
        log = log[log["FLOW_NAME"].isin(log_flows)]
    if log_tables:
        log = log[log["TARGET_TABLE"].isin(log_tables)]

    m1, m2, m3, m4 = st.columns(4)
    m1.metric("Runs", len(log))
    m2.metric("Completed", int(log["JOB_COMPLETED"].fillna(False).astype(bool).sum()))
    m3.metric("With errors", int(log["ERROR_MESSAGE"].fillna("").astype(str).str.len().gt(0).sum()))
    durations = pd.to_numeric(log["DURATION"], errors="coerce")
    m4.metric("Avg duration", f"{durations.mean():.1f}" if durations.notna().any() else "–")

    st.dataframe(
        log,
        hide_index=True,
        use_container_width=True,
        column_config={
            "JOB_STARTED": st.column_config.CheckboxColumn(),
            "JOB_COMPLETED": st.column_config.CheckboxColumn(),
            "START_TIME": st.column_config.DatetimeColumn(format="YYYY-MM-DD HH:mm:ss"),
            "END_TIME": st.column_config.DatetimeColumn(format="YYYY-MM-DD HH:mm:ss"),
        },
    )


tab_jobs, tab_log = st.tabs(["Jobs", "Run log"])

# Render the log tab first: the jobs tab uses st.stop() when no job is selected.
with tab_log:
    render_log()

with tab_jobs:
    # ---------- Overview ----------
    flash = st.session_state.pop("flash", None)
    if flash:
        kind, msg = flash
        getattr(st, kind)(msg, icon=":material/check_circle:" if kind == "success" else ":material/info:")
        st.toast(msg, icon=":material/delete:")
    b1, b2, _ = st.columns([1, 1, 6])
    b1.button("Reload", icon=":material/refresh:", on_click=reload)
    new_clicked = b2.button("New job", icon=":material/add:", type="primary")

    with st.spinner("Loading jobs..."):
        try:
            all_jobs = load_jobs(TABLE)
        except Exception as e:
            st.error(f"Could not load `{TABLE}`: {e}")
            st.stop()

    if new_clicked:
        new_job_dialog(all_jobs)

    # ---------- Filters ----------
    f1, f2, f3, f4, f5 = st.columns(5)
    status = f1.segmented_control("Status", ["All", "Enabled", "Disabled"], default="All", key="f_status")
    flow_names = f2.multiselect("Flow name", sorted(all_jobs["FLOW_NAME"].dropna().unique()), key="f_flow")
    db_types = f3.multiselect("Database type", sorted(all_jobs["DATABASE_TYPE"].dropna().unique()), key="f_dbtype")
    import_types = f4.multiselect("Import type", sorted(all_jobs["IMPORT_TYPE"].dropna().unique()), key="f_import")
    operations = f5.multiselect("Operation", sorted(all_jobs["OPERATION_TYPE"].dropna().unique()), key="f_operation")

    enabled_mask = all_jobs["ENABLED"].fillna(False).astype(bool)
    mask = pd.Series(True, index=all_jobs.index)
    if status == "Enabled":
        mask &= enabled_mask
    elif status == "Disabled":
        mask &= ~enabled_mask
    if flow_names:
        mask &= all_jobs["FLOW_NAME"].isin(flow_names)
    if db_types:
        mask &= all_jobs["DATABASE_TYPE"].isin(db_types)
    if import_types:
        mask &= all_jobs["IMPORT_TYPE"].isin(import_types)
    if operations:
        mask &= all_jobs["OPERATION_TYPE"].isin(operations)
    jobs = all_jobs[mask].reset_index(drop=True)

    overview = pd.DataFrame({
        "Enabled": jobs["ENABLED"].fillna(False).astype(bool),
        "Flow": jobs["FLOW_NAME"],
        "Database type": jobs["DATABASE_TYPE"],
        "Description": jobs["DESCRIPTION"],
        "Source": jobs["SOURCE_TABLE"],
        "Target": jobs["TARGET_DATABASE"].fillna("") + "." + jobs["TARGET_SCHEMA"].fillna("") + "." + jobs["TARGET_TABLE"].fillna(""),
        "Import": jobs["IMPORT_TYPE"],
        "Operation": jobs["OPERATION_TYPE"],
        "Timezone": jobs["TIMEZONE"],
    })

    c1, c2, c3 = st.columns(3)
    c1.metric("Jobs", len(jobs))
    c2.metric("Enabled", int(overview["Enabled"].sum()))
    c3.metric("Flows", jobs["FLOW_NAME"].nunique())

    selection = st.dataframe(
        overview,
        hide_index=True,
        use_container_width=True,
        on_select="rerun",
        selection_mode="single-row",
        key=f"jobs_table_{status}_{hash((TABLE, tuple(jobs[KEY]), tuple(flow_names), tuple(db_types), tuple(import_types), tuple(operations)))}",
        column_config={"Enabled": st.column_config.CheckboxColumn()},
    )

    # ---------- Edit form ----------
    selected_rows = selection.selection.rows
    # A stale selection can point past the end after a delete or reload.
    if not selected_rows or selected_rows[0] >= len(jobs):
        st.info("Select a job in the table above to edit it.")
        st.stop()

    job = jobs.iloc[selected_rows[0]].to_dict()
    jid = job[KEY]

    h1, h2 = st.columns([6, 1], vertical_alignment="bottom")
    h1.subheader(f"Edit job: {job['FLOW_NAME']} → {job['TARGET_TABLE']}")
    if h2.button("Delete job", icon=":material/delete:", key=f"delete_{jid}", use_container_width=True):
        delete_job_dialog(job)
    st.caption(f"ID: `{jid}`")

    with st.form(f"edit_{jid}"):
        values = job_form_fields(job, jid)
        submitted = st.form_submit_button("Save job", type="primary", icon=":material/save:")

    if values["IMPORT_TYPE"] == "INCREMENTAL" and not values["INCREMENTAL_COLUMN"]:
        st.warning("INCREMENTAL import requires INCREMENTAL_COLUMN.")

    if submitted:
        new = to_row(values)
        if all(new[c] == job[c] for c in EDITABLE):
            st.info("No changes to save.")
        else:
            try:
                updated = update_job(job, new)
                if updated == 0:
                    st.error("No row matched — the job was changed by someone else. Click Reload and try again.")
                else:
                    reload()
                    st.toast("Saved.", icon=":material/check_circle:")
                    st.rerun()
            except Exception as e:
                st.error(f"Save failed: {e}")
