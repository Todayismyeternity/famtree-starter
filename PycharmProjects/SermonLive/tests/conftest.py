import pytest


@pytest.fixture(autouse=True)
def isolated_usage_journal(monkeypatch, tmp_path):
    monkeypatch.setenv('SERMON_USAGE_DIAGNOSTICS_DIR', str(tmp_path / 'usageDiagnostics'))
