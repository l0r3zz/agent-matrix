"""Hub account commands talk to Synapse admin inside the pod."""

import json
import subprocess

import pytest
from click.testing import CliRunner

from amctl.services import hub_users
from amctl.services.hub_users import HubUserError
from amctl_cli.cli import main as cli_main


def _proc(stdout: str, *, code: int = 0, stderr: str = ""):
    return subprocess.CompletedProcess(args=[], returncode=code, stdout=stdout, stderr=stderr)


def _http(body: dict, status: int) -> str:
    return json.dumps(body) + f"\n{status}"


def _reply(monkeypatch, responses: list[str]):
    """Each response is a full curl stdout, including the HTTP status line."""
    calls = []

    def run(cmd, input=None, **_kwargs):
        calls.append({"cmd": cmd, "input": input})
        return _proc(responses.pop(0))

    monkeypatch.setattr(hub_users, "pod_and_token", lambda: ("pod-1", "TOKEN"))
    monkeypatch.setattr(hub_users.subprocess, "run", run)
    return calls


def test_mxid_accepts_localpart_and_same_server():
    assert hub_users.mxid_for("bruce") == "@bruce:v-site.net"
    assert hub_users.mxid_for("@admin:v-site.net") == "@admin:v-site.net"
    with pytest.raises(HubUserError):
        hub_users.mxid_for("@bruce:example.com")
    with pytest.raises(HubUserError):
        hub_users.mxid_for("has space")


def test_create_sends_password_on_stdin_and_not_as_admin(monkeypatch):
    calls = _reply(monkeypatch, [
        _http({"errcode": "M_NOT_FOUND"}, 404),
        _http({"name": "@p:v-site.net", "admin": False}, 200),
        _http({"name": "@p:v-site.net", "admin": False, "displayname": "P"}, 200),
    ])
    created = hub_users.create_user("p", password="s3cret", displayname="P")
    assert created["admin"] is False
    put = calls[1]
    assert put["input"] is not None
    body = json.loads(put["input"])
    assert body["password"] == "s3cret"
    assert body["admin"] is False
    assert body["displayname"] == "P"
    argv = " ".join(put["cmd"])
    assert "s3cret" not in argv
    assert "-i" in put["cmd"]
    assert "--data-binary" in put["cmd"]
    assert "@-" in put["cmd"]
    assert "/_synapse/admin/v2/users/%40p%3Av-site.net" in put["cmd"][-1]
    assert put["cmd"][:4] == ["kubectl", "exec", "-i", "-n"]


def test_create_refuses_an_existing_account(monkeypatch):
    _reply(monkeypatch, [_http({"name": "@p:v-site.net"}, 200)])
    with pytest.raises(HubUserError, match="already exists"):
        hub_users.create_user("p", password="s3cret")


def test_modify_sends_only_the_field_that_changed(monkeypatch):
    calls = _reply(monkeypatch, [
        _http({"name": "@p:v-site.net"}, 200),
        _http({"name": "@p:v-site.net", "displayname": "Two"}, 200),
        _http({"name": "@p:v-site.net", "displayname": "Two"}, 200),
    ])
    hub_users.modify_user("p", displayname="Two")
    body = json.loads(calls[1]["input"])
    assert body == {"displayname": "Two"}


def test_reactivate_requires_a_password():
    with pytest.raises(HubUserError, match="password"):
        hub_users.modify_user("p", deactivated=False)


def test_delete_deactivates_without_erase(monkeypatch):
    calls = _reply(monkeypatch, [
        _http({"name": "@p:v-site.net"}, 200),
        _http({}, 200),
    ])
    result = hub_users.delete_user("p")
    assert result == {"name": "@p:v-site.net", "deactivated": True, "erased": False}
    assert json.loads(calls[1]["input"]) == {"erase": False}
    assert "/_synapse/admin/v1/deactivate/%40p%3Av-site.net" in calls[1]["cmd"][-1]


def test_delete_erase_sets_the_flag(monkeypatch):
    calls = _reply(monkeypatch, [
        _http({"name": "@p:v-site.net"}, 200),
        _http({}, 200),
    ])
    hub_users.delete_user("p", erase=True)
    assert json.loads(calls[1]["input"]) == {"erase": True}


@pytest.mark.parametrize(
    "kwargs",
    [
        {"deactivated": True},
        {"locked": True},
        {"suspended": True},
        {"admin": False},
        {"shadow_ban": True},
    ],
)
def test_fleet_admin_is_protected_before_any_call(monkeypatch, kwargs):
    def run(*_args, **_kwargs):
        raise AssertionError("kubectl should not run")

    monkeypatch.setattr(hub_users.subprocess, "run", run)
    with pytest.raises(HubUserError, match="allow-fleet-admin"):
        hub_users.modify_user("@admin:v-site.net", **kwargs)


def test_delete_refuses_the_account_that_owns_the_admin_token(monkeypatch):
    monkeypatch.setattr(hub_users, "_token_account_ids", lambda: {"@keeper:v-site.net"})

    def run(*_args, **_kwargs):
        raise AssertionError("kubectl should not run")

    monkeypatch.setattr(hub_users.subprocess, "run", run)
    with pytest.raises(HubUserError, match="admin token"):
        hub_users.delete_user("keeper")


def test_fleet_admin_delete_is_protected_before_any_call(monkeypatch):
    def run(*_args, **_kwargs):
        raise AssertionError("kubectl should not run")

    monkeypatch.setattr(hub_users.subprocess, "run", run)
    with pytest.raises(HubUserError, match="allow-fleet-admin"):
        hub_users.delete_user("admin", erase=True)


def test_failure_output_redacts_the_token_and_password(monkeypatch):
    state = {"n": 0}

    def run(cmd, input=None, **_kwargs):
        state["n"] += 1
        if state["n"] == 1:
            return _proc(_http({"errcode": "M_NOT_FOUND"}, 404))
        return _proc("", code=1, stderr=f"called with TOKEN and s3cret in {cmd}")

    monkeypatch.setattr(hub_users, "pod_and_token", lambda: ("pod-1", "TOKEN"))
    monkeypatch.setattr(hub_users.subprocess, "run", run)
    with pytest.raises(HubUserError) as caught:
        hub_users.create_user("p", password="s3cret")
    message = str(caught.value)
    assert "TOKEN" not in message
    assert "s3cret" not in message
    assert "[redacted]" in message


def test_list_pages_and_can_include_deactivated(monkeypatch):
    calls = _reply(monkeypatch, [
        json.dumps({"users": [{"name": "@a:v-site.net"}], "next_token": "100"}) + "\n200",
        json.dumps({"users": [{"name": "@b:v-site.net"}]}) + "\n200",
    ])
    found = hub_users.list_users(include_deactivated=True)
    assert [item["name"] for item in found] == ["@a:v-site.net", "@b:v-site.net"]
    assert "deactivated=true" in calls[0]["cmd"][-1]
    assert "from=100" in calls[1]["cmd"][-1]


def test_cli_create_hides_a_supplied_password(monkeypatch):
    seen = {}

    def create_user(user, **kwargs):
        seen["user"] = user
        seen.update(kwargs)
        return {"name": "@p:v-site.net", "admin": False}

    monkeypatch.setattr(hub_users, "create_user", create_user)
    result = CliRunner().invoke(cli_main, ["user", "create", "p", "--password", "s3cret"])
    assert result.exit_code == 0, result.output
    assert "s3cret" not in result.output
    assert seen["password"] == "s3cret"
    assert seen["admin"] is False


def test_cli_create_prints_a_generated_password_once(monkeypatch):
    monkeypatch.setattr("amctl_cli.cli.secrets.token_urlsafe", lambda _n: "generated-secret")
    monkeypatch.setattr(hub_users, "create_user", lambda *_a, **_k: {"name": "@p:v-site.net", "admin": False})
    result = CliRunner().invoke(cli_main, ["user", "create", "p", "--generate"])
    assert result.exit_code == 0, result.output
    assert result.output.count("generated-secret") == 1


def test_cli_erase_requires_yes(monkeypatch):
    def delete_user(*_args, **_kwargs):
        raise AssertionError("delete should not run")

    monkeypatch.setattr(hub_users, "delete_user", delete_user)
    result = CliRunner().invoke(cli_main, ["user", "delete", "p", "--erase"])
    assert result.exit_code != 0
    assert "--yes" in result.output


def test_cli_delete_abort_skips_the_call(monkeypatch):
    def delete_user(*_args, **_kwargs):
        raise AssertionError("delete should not run")

    monkeypatch.setattr(hub_users, "delete_user", delete_user)
    result = CliRunner().invoke(cli_main, ["user", "delete", "p"], input="n\n")
    assert result.exit_code != 0
    assert "Aborted" in result.output
