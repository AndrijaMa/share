import os

import nipyapi

PAT = ""  # don't hardcode the token

# NiFi API base = DESCRIBE OPENFLOW RUNTIME server_url with /nifi/ -> /nifi-api
RUNTIME_URL = "https://of2--sfseeurope-ie-demo99.snowflakecomputing.app/demo-100/nifi-api"


def connect(url: str, pat: str) -> None:
    cfg = nipyapi.config.nifi_config
    cfg.host = url.rstrip("/")
    # Openflow runtime accepts the Snowflake PAT as a Bearer token
    cfg.api_key = {"bearerAuth": pat}
    cfg.api_key_prefix = {"bearerAuth": "Bearer"}
    cfg.verify_ssl = True
    cfg.api_client = None  # force a fresh client with the new config


connect(RUNTIME_URL, PAT)
flow_api = nipyapi.nifi.FlowApi()

about = flow_api.get_about_info().about
print(about.title, about.version, about.uri)
print("identity:", flow_api.get_current_user().identity)

root = flow_api.get_flow(id="root")
for pg in root.process_group_flow.flow.process_groups:
    print(pg.component.id, pg.component.name)
