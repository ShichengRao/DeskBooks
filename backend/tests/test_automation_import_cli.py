"""The command-line importer (`python -m app.automation_import`).

What it skips has to follow the database, not the import-state file
beside it: restoring a backup rolls back the one and not the other."""

from __future__ import annotations

import hashlib
import json
import shutil
import sys
from datetime import date
from decimal import Decimal
from types import SimpleNamespace

import pytest
from sqlalchemy import create_engine
from sqlalchemy.orm import Session

from app import automation_import, staging
from app.models import (
    Account,
    AccountBalance,
    AccountCategory,
    AccountType,
    Base,
    ImportBatch,
    NetWorthSnapshot,
    SignConvention,
    Transaction,
)


class Cli:
    """One profile database on disk plus a staging tree to import from."""

    def __init__(self, tmp_path, monkeypatch):
        self.db_path = tmp_path / "app.db"
        self.backup_path = tmp_path / "backup.db"
        self.staging_dir = tmp_path / "import-staging"
        self.staging_dir.mkdir()
        self.state_path = self.staging_dir / "import-state.json"
        self.entries: list[dict] = []
        self.monkeypatch = monkeypatch
        self.engine = create_engine(f"sqlite:///{self.db_path}")
        Base.metadata.create_all(self.engine)
        monkeypatch.setattr(automation_import, "init_db", lambda: None)
        monkeypatch.setattr(automation_import, "SessionLocal", self.session)
        monkeypatch.setattr(
            automation_import, "get_active_profile", lambda: SimpleNamespace(slug="personal")
        )
        with self.session() as db:
            account = Account(
                name="Checking",
                account_category=AccountCategory.bank,
                type=AccountType.checking,
                sign_convention=SignConvention.outflow_negative,
            )
            db.add(account)
            db.commit()
            self.account_id = account.id

    def session(self) -> Session:
        return Session(self.engine)

    def backup(self) -> None:
        self.engine.dispose()
        shutil.copy2(self.db_path, self.backup_path)

    def restore(self) -> None:
        self.engine.dispose()
        shutil.copy2(self.backup_path, self.db_path)

    def _stage(self, name: str, payload: dict, **entry) -> str:
        path = self.staging_dir / name
        data = json.dumps(payload).encode()
        path.write_bytes(data)
        sha256 = hashlib.sha256(data).hexdigest()
        self.entries.append({"path": str(path), "sha256": sha256, **entry})
        (self.staging_dir / "manifest.jsonl").write_text(
            "".join(json.dumps(e) + "\n" for e in self.entries)
        )
        return sha256

    def stage_statement(self, name: str = "statement.json", rows: int = 2) -> str:
        return self._stage(
            name,
            {
                "format": "deskbooks.staged-transactions/v1",
                "account_id": self.account_id,
                "transactions": [
                    {
                        "id": f"txn_{i}",
                        "date": f"2026-07-{10 + i:02d}",
                        "description": f"COFFEE {i}",
                        "amount": "-4.50",
                        "pending": False,
                    }
                    for i in range(rows)
                ],
            },
            kind="statement",
            account_id=self.account_id,
            importer_name="staged_json",
        )

    def stage_balances(self) -> str:
        return self._stage(
            "balances.json",
            {
                "format": "deskbooks.staged-balances/v1",
                "as_of": "2026-07-30",
                "balances": [{"account_id": self.account_id, "balance": "1234.56"}],
            },
            kind="balances",
        )

    def run(self, *flags: str) -> None:
        argv = [
            "automation_import",
            *("--manifest", str(self.staging_dir / "manifest.jsonl")),
            *("--staging-dir", str(self.staging_dir)),
            *("--state", str(self.state_path)),
            *("--apply", "--no-backup", *flags),
        ]
        self.monkeypatch.setattr(sys, "argv", argv)
        automation_import.main()

    def count(self, model) -> int:
        with self.session() as db:
            return db.query(model).count()


@pytest.fixture()
def cli(tmp_path, monkeypatch):
    cli = Cli(tmp_path, monkeypatch)
    yield cli
    cli.engine.dispose()


def test_a_statement_can_be_imported_again_after_a_restore(cli):
    sha256 = cli.stage_statement()
    cli.backup()
    cli.run()
    assert cli.count(Transaction) == 2

    cli.restore()
    assert cli.count(Transaction) == 0
    # The premise: the restore did not touch the state file.
    assert sha256 in staging.load_state(cli.state_path)["applied_sha256"]

    cli.run()
    assert cli.count(Transaction) == 2


def test_an_import_still_in_the_database_is_not_repeated(cli, capsys):
    cli.stage_statement()
    cli.run()
    cli.run()
    assert "skip already applied: statement.json" in capsys.readouterr().out
    assert cli.count(Transaction) == 2
    assert cli.count(ImportBatch) == 1


def test_an_empty_file_is_still_remembered(cli, capsys):
    cli.stage_statement("empty.json", rows=0)
    cli.run()
    cli.run()
    assert "skip already applied: empty.json" in capsys.readouterr().out
    assert cli.count(ImportBatch) == 0


def test_balances_can_be_imported_again_after_a_restore(cli):
    cli.stage_balances()
    cli.backup()
    cli.run("--apply-balances")
    assert cli.count(NetWorthSnapshot) == 1

    cli.restore()
    assert cli.count(NetWorthSnapshot) == 0

    cli.run("--apply-balances")
    assert cli.count(NetWorthSnapshot) == 1


def test_a_balance_corrected_by_hand_is_not_overwritten(cli):
    cli.stage_balances()
    cli.run("--apply-balances")
    with cli.session() as db:
        db.query(AccountBalance).one().balance = Decimal("2000.00")
        db.commit()

    cli.run("--apply-balances")
    with cli.session() as db:
        assert db.query(AccountBalance).one().balance == Decimal("2000.00")
        assert db.query(NetWorthSnapshot).one().snapshot_date == date(2026, 7, 30)


def test_a_dismissed_file_stays_out(cli):
    """Rows removed by a restore on purpose must not return with the next
    run. Dismissing the file is how the Import page says so."""
    sha256 = cli.stage_statement()
    staging.save_state(cli.state_path, {"dismissed_sha256": {sha256: {"profile": "personal"}}})
    cli.run()
    assert cli.count(Transaction) == 0


def test_an_overwritten_file_is_judged_by_its_current_contents(cli):
    """Two fetches on one day write the same path, leaving a manifest line
    whose sha256 no longer matches the file. Dismissing the file names the
    current one, so the old line must not let it in."""
    cli.stage_statement(rows=1)
    current = cli.stage_statement(rows=2)
    staging.save_state(cli.state_path, {"dismissed_sha256": {current: {"profile": "personal"}}})
    cli.run()
    assert cli.count(Transaction) == 0
