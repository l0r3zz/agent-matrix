"""Synapse hub accounts on v-site.net.

Human Matrix clients sign in at https://matrix.v-site.net/. The admin API is
not on the public ingress. Calls run inside the Synapse pod with the fleet
admin token. Passwords travel on stdin, not on the kubectl argument list.
"""

import base64
import json
import subprocess
import urllib.parse

from amctl.services.matrix import SYNAPSE_ADMIN_TOKEN_FILE

SERVER_NAME = "v-site.net"
FLEET_ADMIN = "@admin:v-site.net"


class HubUserError(Exception):
    """A hub user change could not be made."""


def mxid_for(value: str) -> str:
    """Return @localpart:v-site.net. Accept a full id only for that server."""
    text = value.strip()
    if text.startswith("@"):
        local, sep, domain = text[1:].partition(":")
        if not sep or domain != SERVER_NAME or not _localpart_ok(local):
            raise HubUserError(f"user must be a localpart or @{SERVER_NAME} id")
        return f"@{local}:{SERVER_NAME}"
    if not _localpart_ok(text):
        raise HubUserError("localpart must not contain @, :, or whitespace")
    return f"@{text}:{SERVER_NAME}"


def list_users(*, name: str | None = None, include_deactivated: bool = False) -> list[dict]:
    """Return hub accounts. Deactivated accounts stay out unless asked for."""
    users: list[dict] = []
    offset = "0"
    while True:
        query = {
            "from": offset,
            "limit": "100",
            "guests": "false",
            "deactivated": "true" if include_deactivated else "false",
        }
        if name:
            query["name"] = name
        code, data = _synapse("GET", "/_synapse/admin/v2/users?" + urllib.parse.urlencode(query))
        if code != 200:
            raise HubUserError(f"synapse admin returned {code} listing users")
        users.extend(data.get("users") or [])
        nxt = data.get("next_token")
        if not nxt:
            return users
        offset = str(nxt)


def show_user(user: str) -> dict:
    """Return one hub account."""
    mxid = mxid_for(user)
    found = _get_user(mxid)
    if found is None:
        raise HubUserError(f"{mxid} does not exist")
    return found


def create_user(
    user: str,
    *,
    password: str,
    displayname: str | None = None,
    admin: bool = False,
    user_type: str | None = None,
    avatar_url: str | None = None,
    email: str | None = None,
    locked: bool = False,
    suspended: bool = False,
    allow_fleet_admin: bool = False,
) -> dict:
    """Create a hub account. A new account is not a server admin unless asked."""
    mxid = mxid_for(user)
    if mxid == FLEET_ADMIN and not allow_fleet_admin:
        raise HubUserError(f"refusing to create {FLEET_ADMIN}; pass --allow-fleet-admin")
    if not password:
        raise HubUserError("password is required")
    if _get_user(mxid) is not None:
        raise HubUserError(f"{mxid} already exists")
    body: dict = {"password": password, "admin": bool(admin)}
    if displayname is not None:
        body["displayname"] = displayname
    if avatar_url is not None:
        body["avatar_url"] = avatar_url
    if user_type is not None:
        body["user_type"] = _user_type_value(user_type)
    if email is not None:
        body["threepids"] = [{"medium": "email", "address": email}]
    if locked:
        body["locked"] = True
    if suspended:
        body["suspended"] = True
    _put_user(mxid, body)
    created = _get_user(mxid)
    if created is None:
        raise HubUserError(f"{mxid} was not readable after create")
    return created


def modify_user(
    user: str,
    *,
    password: str | None = None,
    displayname: str | None = None,
    admin: bool | None = None,
    user_type: str | None = None,
    avatar_url: str | None = None,
    emails: list[str] | None = None,
    locked: bool | None = None,
    suspended: bool | None = None,
    deactivated: bool | None = None,
    logout_devices: bool | None = None,
    shadow_ban: bool | None = None,
    allow_fleet_admin: bool = False,
) -> dict:
    """Change only the fields the caller set. Reactivation requires a password."""
    mxid = mxid_for(user)
    if deactivated is False and not password:
        raise HubUserError("reactivation requires a new password")
    if logout_devices is not None and password is None:
        raise HubUserError("--logout-devices applies only when the password changes")
    _guard_fleet_admin(
        mxid,
        deactivated=deactivated is True,
        erase=False,
        locked=locked is True,
        suspended=suspended is True,
        clear_admin=admin is False,
        shadow_ban=shadow_ban is True,
        allow_fleet_admin=allow_fleet_admin,
    )
    body: dict = {}
    if password is not None:
        body["password"] = password
        body["logout_devices"] = bool(logout_devices)
    if displayname is not None:
        body["displayname"] = displayname
    if admin is not None:
        body["admin"] = admin
    if user_type is not None:
        body["user_type"] = _user_type_value(user_type)
    if avatar_url is not None:
        body["avatar_url"] = avatar_url
    if emails is not None:
        body["threepids"] = [{"medium": "email", "address": item} for item in emails]
    if locked is not None:
        body["locked"] = locked
    if suspended is not None:
        body["suspended"] = suspended
    if deactivated is not None:
        body["deactivated"] = deactivated
    if not body and shadow_ban is None:
        raise HubUserError("nothing to change")
    if _get_user(mxid) is None:
        raise HubUserError(f"{mxid} does not exist")
    if body:
        _put_user(mxid, body)
    if shadow_ban is True:
        _synapse("POST", f"/_synapse/admin/v1/users/{_quote(mxid)}/shadow_ban")
    elif shadow_ban is False:
        _synapse("DELETE", f"/_synapse/admin/v1/users/{_quote(mxid)}/shadow_ban")
    updated = _get_user(mxid)
    if updated is None:
        raise HubUserError(f"{mxid} was not readable after modify")
    return updated


def delete_user(user: str, *, erase: bool = False, allow_fleet_admin: bool = False) -> dict:
    """Deactivate a hub account. Erase is irreversible."""
    mxid = mxid_for(user)
    _guard_fleet_admin(
        mxid,
        deactivated=True,
        erase=erase,
        locked=False,
        suspended=False,
        clear_admin=False,
        shadow_ban=False,
        allow_fleet_admin=allow_fleet_admin,
    )
    if _get_user(mxid) is None:
        raise HubUserError(f"{mxid} does not exist")
    _synapse(
        "POST",
        f"/_synapse/admin/v1/deactivate/{_quote(mxid)}",
        {"erase": bool(erase)},
    )
    return {"name": mxid, "deactivated": True, "erased": bool(erase)}


def _localpart_ok(local: str) -> bool:
    return bool(local) and "@" not in local and ":" not in local and not any(ch.isspace() for ch in local)


def _user_type_value(user_type: str):
    if user_type == "none":
        return None
    if user_type not in ("bot", "support"):
        raise HubUserError("user type must be bot, support, or none")
    return user_type


def _token_account_ids() -> set[str]:
    """Accounts whose deactivation would invalidate the admin token.

    A puppet token's syt_ prefix is the target user. The row owner is the
    account Synapse deletes the token from. Both have to stay.
    """
    path = SYNAPSE_ADMIN_TOKEN_FILE
    if not path.is_file():
        return set()
    token = path.read_text().strip()
    found: set[str] = set()
    local = _syt_localpart(token)
    if local:
        found.add(f"@{local}:{SERVER_NAME}")
    owner = _token_row_owner(token)
    if owner:
        found.add(owner)
    return found


def _syt_localpart(token: str) -> str | None:
    parts = token.split("_")
    if len(parts) < 2 or parts[0] != "syt":
        return None
    blob = parts[1]
    pad = "=" * ((4 - len(blob) % 4) % 4)
    try:
        local = base64.b64decode(blob + pad).decode()
    except (ValueError, UnicodeDecodeError):
        return None
    if not _localpart_ok(local):
        return None
    return local


def _token_row_owner(token: str) -> str | None:
    """Return access_tokens.user_id for this token. Empty when the row is gone."""
    try:
        pod, _token = pod_and_token()
    except HubUserError:
        return None
    proc = subprocess.run(
        [
            "kubectl", "exec", "-i", "-n", "matrix", pod, "-c", "matrix", "--",
            "python3", "-c", _TOKEN_OWNER_PY,
        ],
        input=token,
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    owner = proc.stdout.strip()
    if owner.startswith("@") and owner.endswith(f":{SERVER_NAME}"):
        return owner
    return None


_TOKEN_OWNER_PY = r"""
import sys
from pathlib import Path
import psycopg2
token = sys.stdin.read().strip()
db = {}
in_args = False
in_db = False
for line in Path("/tmp/synapse.yaml").read_text().splitlines():
    if line.startswith("database:"):
        in_db = True
        continue
    if not in_db:
        continue
    if line and not line.startswith(" "):
        break
    indent = len(line) - len(line.lstrip(" "))
    key, sep, val = line.strip().partition(":")
    if not sep:
        continue
    if key == "args":
        in_args = True
        continue
    if in_args and indent >= 4:
        db[key] = val.strip().strip("'\"")
conn = psycopg2.connect(
    host=db["host"],
    port=int(db.get("port") or 5432),
    dbname=db["dbname"],
    user=db["user"],
    password=db["password"],
)
cur = conn.cursor()
cur.execute("SELECT user_id FROM access_tokens WHERE token = %s", (token,))
row = cur.fetchone()
conn.close()
sys.stdout.write(row[0] if row else "")
"""


def _guard_fleet_admin(
    mxid: str,
    *,
    deactivated: bool,
    erase: bool,
    locked: bool,
    suspended: bool,
    clear_admin: bool,
    shadow_ban: bool,
    allow_fleet_admin: bool,
) -> None:
    if allow_fleet_admin:
        return
    protected = {FLEET_ADMIN}
    if mxid != FLEET_ADMIN:
        protected.update(_token_account_ids())
    if mxid not in protected:
        return
    hits = [
        label
        for label, flagged in (
            ("deactivate", deactivated),
            ("erase", erase),
            ("lock", locked),
            ("suspend", suspended),
            ("clear admin", clear_admin),
            ("shadow-ban", shadow_ban),
        )
        if flagged
    ]
    if hits:
        if mxid == FLEET_ADMIN:
            why = "the fleet admin membership repair logs in as"
        else:
            why = "an account that owns the am-ctl admin token"
        raise HubUserError(
            f"refusing to {', '.join(hits)} {mxid}; {why}; pass --allow-fleet-admin"
        )


def _quote(mxid: str) -> str:
    return urllib.parse.quote(mxid, safe="")


def _get_user(mxid: str) -> dict | None:
    code, data = _synapse("GET", f"/_synapse/admin/v2/users/{_quote(mxid)}")
    if code == 404:
        return None
    if code != 200:
        raise HubUserError(f"synapse admin returned {code} for {mxid}")
    return data


def _put_user(mxid: str, body: dict) -> None:
    code, _data = _synapse("PUT", f"/_synapse/admin/v2/users/{_quote(mxid)}", body)
    if code not in (200, 201):
        raise HubUserError(f"synapse admin returned {code} writing {mxid}")


def pod_and_token() -> tuple[str, str]:
    """Read the fleet admin token and the current Synapse pod name."""
    path = SYNAPSE_ADMIN_TOKEN_FILE
    if not path.is_file():
        raise HubUserError(f"synapse admin token file is missing: {path}")
    token = path.read_text().strip()
    if not token:
        raise HubUserError("synapse admin token file is empty")
    proc = subprocess.run(
        [
            "kubectl", "get", "pods", "-n", "matrix",
            "-l", "app.kubernetes.io/instance=matrix-synapse,app.kubernetes.io/name=matrix",
            "-o", "jsonpath={.items[0].metadata.name}",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    pod = proc.stdout.strip()
    if proc.returncode != 0 or not pod:
        raise HubUserError("synapse pod not found")
    return pod, token


def _synapse(method: str, path: str, body: dict | None = None) -> tuple[int, dict]:
    pod, token = pod_and_token()
    secrets = [token]
    if body and isinstance(body.get("password"), str):
        secrets.append(body["password"])
    kubectl = ["kubectl", "exec"]
    if body is not None:
        kubectl.append("-i")
    kubectl.extend(["-n", "matrix", pod, "-c", "matrix", "--"])
    cmd = [
        *kubectl,
        "curl", "-sS", "--max-time", "20",
        "-w", "\n%{http_code}",
        "-X", method,
        "-H", f"Authorization: Bearer {token}",
        "-H", "Content-Type: application/json",
    ]
    payload = None
    if body is not None:
        cmd.extend(["--data-binary", "@-"])
        payload = json.dumps(body)
    cmd.append(f"http://localhost:8008{path}")
    proc = subprocess.run(
        cmd,
        input=payload,
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        detail = _redact(proc.stderr or proc.stdout, secrets).strip()
        raise HubUserError(f"synapse admin call failed: {detail[:400]}")
    text, _, raw_code = proc.stdout.rpartition("\n")
    try:
        code = int(raw_code.strip())
    except ValueError as exc:
        raise HubUserError("synapse admin call returned no HTTP status") from exc
    parsed: dict = {}
    stripped = text.strip()
    if stripped:
        try:
            loaded = json.loads(stripped)
        except json.JSONDecodeError as exc:
            raise HubUserError("synapse admin call returned non-JSON") from exc
        if isinstance(loaded, dict):
            parsed = loaded
    if code >= 400 and code != 404:
        message = _redact(str(parsed.get("error") or stripped), secrets)
        raise HubUserError(f"synapse admin returned {code}: {message}")
    return code, parsed


def _redact(text: str, secrets: list[str]) -> str:
    for secret in secrets:
        if secret:
            text = text.replace(secret, "[redacted]")
    return text
