# Configuring `RUNTIME_URL` for `nifi_list_pgs_nipyapi.py`

`RUNTIME_URL` must point to the **NiFi REST API of a specific Openflow runtime**, not to the
Openflow control-plane UI.

```
https://<ingress-host>/<runtime-key>/nifi-api
```

| Part | Example (`demo` runtime) | Where it comes from |
| --- | --- | --- |
| `<ingress-host>` | `of2--sfseeurope-ie-demo99.snowflakecomputing.app` | Host of the runtime's `server_url` (`of--`, `of2--`, `of3--` … depending on deployment) |
| `<runtime-key>` | `demo-100` | The runtime's `key` (not its display name) |
| `/nifi-api` | `/nifi-api` | Fixed suffix for the REST API |

## Common mistakes

| Wrong URL | Symptom |
| --- | --- |
| `https://<account>.openflow.<region>.snowflakecomputing.com/nifi-api` (control-plane UI) | HTTP 200 but **HTML** → `r.json()` / nipyapi fails with a decode error |
| `.../demo-100/nifi/` (UI path, not API) | HTML instead of JSON |
| Runtime display name instead of key (`.../demo/nifi-api`) | HTTP 503 / 404 |
| Right key, wrong host (`of--` instead of `of2--`) | HTTP 401 with empty body |

## Option 1 — SQL (recommended)

1. Find the runtime and its key:

   ```sql
   USE ROLE OPENFLOW_ADMIN;
   SHOW OPENFLOW RUNTIMES IN ACCOUNT;
   ```

   Note the `name` (e.g. `demo`) and `key` (e.g. `demo-100`) of an `ACTIVE` runtime.

2. Get its `server_url`:

   ```sql
   DESCRIBE OPENFLOW RUNTIME ADMIN.OPENFLOW."demo";
   ```

   Example result:

   ```
   server_url = https://of2--sfseeurope-ie-demo99.snowflakecomputing.app:443/demo-100/nifi/
   ```

   The role needs USAGE/MONITOR on the runtime (the owner role, here `OPENFLOW_ADMIN`, works;
   `ACCOUNTADMIN` without a grant gets "Insufficient privileges").

3. Turn `server_url` into the API URL: replace the trailing `/nifi/` with `/nifi-api`
   (the `:443` port is optional):

   ```
   https://of2--sfseeurope-ie-demo99.snowflakecomputing.app/demo-100/nifi-api
   ```

## Option 2 — Browser

1. In Snowsight open **Ingestion → Openflow**, go to **Runtimes** and open the runtime canvas.
2. Copy the address bar, e.g.
   `https://of2--sfseeurope-ie-demo99.snowflakecomputing.app/demo-100/nifi/#/process-groups/...`
3. Keep everything up to the runtime key and append `/nifi-api`:
   `https://of2--sfseeurope-ie-demo99.snowflakecomputing.app/demo-100/nifi-api`

## Set it in the script

Edit the constant in `nifi_list_pgs_nipyapi.py`:

```python
RUNTIME_URL = "https://of2--sfseeurope-ie-demo99.snowflakecomputing.app/demo-100/nifi-api"
```

The PAT is read from the environment and is sent as `Authorization: Bearer <PAT>`:

```bash
export OPENFLOW_PAT='<your PAT>'
python3 nifi_list_pgs_nipyapi.py
```

## Verify

A correct URL returns JSON from the `about` endpoint:

```bash
curl -s -H "Authorization: Bearer $OPENFLOW_PAT" \
  https://of2--sfseeurope-ie-demo99.snowflakecomputing.app/demo-100/nifi-api/flow/about
# {"about":{"title":"NiFi","version":"2026.12.1.10", ...}}
```

## When it breaks later

If a runtime is **dropped and recreated**, both the ingress host (`of--` → `of2--`) and the key
(`demo` → `demo-100`) can change. If a URL that used to work suddenly returns 503 or 401 while the
PAT still works on other runtimes, repeat Option 1 and update `RUNTIME_URL`.
