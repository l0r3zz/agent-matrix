"""Display-name rewrite does not touch Docker."""

from pathlib import Path

from click.testing import CliRunner

from amctl.provision import ProvisionError, parse_env, rewrite_display_name, validate_display_name
from amctl_cli.cli import main as cli_main

NL = chr(10)

def _env(path: Path, name: str) -> None:
    path.parent.mkdir(parents=True)
    path.write_text(
        "MATRIX_ACCESS_TOKEN=secret-token" + NL
        + "BOT_DISPLAY_NAME=" + name + NL
        + "AGENT_IDENTITY=" + name + NL
        + "A0_API_KEY=secret-key" + NL
    )

def test_validate_display_name_rejects_ids_and_blank():
    assert validate_display_name("  Legolas  ") == "Legolas"
    bad_values = ["", "   ", "@agent0-3:server", "has" + NL + "line", "bad$name"]
    for bad in bad_values:
        try:
            validate_display_name(bad)
        except ProvisionError:
            continue
        raise AssertionError(bad)

def test_rewrite_updates_both_env_files_and_keeps_secrets(tmp_path: Path):
    instance = tmp_path / "agent0-3"
    mcp = instance / "usr" / "workdir" / "matrix-mcp-server" / ".env"
    bot = instance / "usr" / "workdir" / "matrix-bot" / ".env"
    _env(mcp, "Agent0-3")
    _env(bot, "Agent0-3")
    result = rewrite_display_name(instance, "Legolas")
    assert result["display_name"] == "Legolas"
    for path in (mcp, bot):
        values = parse_env(path.read_text())
        assert values["BOT_DISPLAY_NAME"] == "Legolas"
        assert values["AGENT_IDENTITY"] == "Legolas"
        assert values["MATRIX_ACCESS_TOKEN"] == "secret-token"
        assert values["A0_API_KEY"] == "secret-key"

def test_cli_rename_no_restart_does_not_call_docker(tmp_path: Path, monkeypatch):
    instance = tmp_path / "agent0-3"
    _env(instance / "usr" / "workdir" / "matrix-mcp-server" / ".env", "Agent0-3")
    called = []
    monkeypatch.setattr(
        "amctl.provision.restart_gateway",
        lambda name, host=None: called.append(name),
    )
    result = CliRunner().invoke(
        cli_main,
        ["agents", "rename", "agent0-3", "Legolas", "--base-dir", str(tmp_path), "--no-restart"],
    )
    assert result.exit_code == 0, result.output
    assert called == []
    assert "Legolas" in result.output
    values = parse_env((instance / "usr" / "workdir" / "matrix-mcp-server" / ".env").read_text())
    assert values["BOT_DISPLAY_NAME"] == "Legolas"
