import os
import requests

PAT = ""  # don't hardcode the token
RUNTIME_URL = "https://of2--sfseeurope-ie-demo99.snowflakecomputing.app/demo-100/nifi-api"

def get_session(pat: str) -> requests.Session:
    s = requests.Session()
    s.headers.update({
        "Authorization": f"Bearer {pat}",
        "Accept": "application/json",
        "Content-Type": "application/json",
    })
    return s

session = get_session(PAT)

r = session.get(f"{RUNTIME_URL}/flow/about", timeout=30)
r.raise_for_status()
print(r.json())

root = session.get(f"{RUNTIME_URL}/flow/process-groups/root", timeout=30).json()
for pg in root["processGroupFlow"]["flow"]["processGroups"]:
    print(pg["component"]["id"], pg["component"]["name"])