"""The run's loaded_tables: each bronze table a load wrote, then the silver and gold models dbt built."""

from __future__ import annotations

import importlib
import json
import logging
from pathlib import Path

import pytest
from aria_connector_sdk.sdk import CommandFailed, RunContext

from pep_connector import loaded_tables, transform
from pep_connector.connector import PepConnector
from pep_connector.email_connector import PepEmailConnector
from pep_connector.load import BronzeLoad
from pep_connector.prepare import PreparedRun

# The module (the package exports the connector instance under the same name).
connector_module = importlib.import_module("pep_connector.connector")
BQ = {"development": "hospitalityops-dev", "production": "hospitalityops"}


def _ctx(tmp_path: Path, **config: object) -> RunContext:
    return RunContext(
        run_id="r1",
        org_id="org",
        connection_id="c1",
        connector_key="pep",
        config={"org_id": "42", "development_property_id": "p1", "production_property_id": "p2", **config},
        params={},
        state={},
        work_dir=tmp_path,
        session_path=None,
        logger=logging.getLogger("test"),
        secret_env={},
        auth_option="direct",
    )


def run_results(target: Path, *models: tuple[str, str, int | None]) -> None:
    """dbt's run_results.json and manifest.json for models (relation, status, rows)."""
    target.mkdir(parents=True, exist_ok=True)
    results, nodes = [], {}
    for relation, status, rows in models:
        project, dataset, table = relation.split(".")
        uid = f"model.pep.{table}"
        response = {"_message": "MERGE", "code": "MERGE"}
        if rows is not None:
            response["rows_affected"] = rows
        results.append(
            {"unique_id": uid, "status": status, "adapter_response": response, "relation_name": f"`{project}`.`{dataset}`.`{table}`"}
        )
        nodes[uid] = {"database": project, "schema": dataset, "alias": table, "name": table}
    (target / "run_results.json").write_text(json.dumps({"results": results}))
    (target / "manifest.json").write_text(json.dumps({"nodes": nodes}))


@pytest.fixture
def fake_dbt(tmp_path, monkeypatch):
    """dbt that builds one silver and one gold table per warehouse; returns the argv of each run."""
    monkeypatch.setattr(transform, "dbt_project_dir", lambda: tmp_path)
    monkeypatch.setattr(transform, "dbt_executable", lambda: Path("/bin/dbt"))
    monkeypatch.setattr(connector_module, "_ensure_sources", lambda ctx: None)
    calls: list[list[str]] = []

    def run_command(argv, **kw):
        calls.append(argv)
        assert kw["step"] == "transform"
        project = kw["env"]["DBT_BIGQUERY_PROJECT"]
        prop = json.loads(argv[argv.index("--vars") + 1])["property_id"]
        target = Path(argv[argv.index("--target-path") + 1])
        run_results(
            target,
            (f"{project}.silver_42.SILVER_{prop}", "success", 120),
            (f"{project}.gold_42.GOLD_{prop}", "success", 30),
        )
        return 0

    return run_command, calls


def _silver_gold(project: str, prop: str) -> list[dict]:
    return [
        {"project": project, "dataset": "silver_42", "table": f"SILVER_{prop}", "rows": 120, "kind": "silver"},
        {"project": project, "dataset": "gold_42", "table": f"GOLD_{prop}", "rows": 30, "kind": "gold"},
    ]


def test_the_helper_is_the_shared_copy() -> None:
    assert loaded_tables.KINDS == ("raw", "reports", "bronze", "silver", "gold")
    assert loaded_tables.kind_of("bronze_42") == "bronze"
    assert loaded_tables.kind_of("gold_42") == "gold"


def test_dbt_reports_silver_and_gold_for_each_warehouse(tmp_path, fake_dbt) -> None:
    run_command, calls = fake_dbt
    ctx = _ctx(tmp_path, environments=["development", "production"])
    ctx.run_command = run_command  # type: ignore[method-assign]
    assert transform.run_dbt(ctx) == ["development", "production"]
    assert loaded_tables.tables(ctx) == _silver_gold(BQ["development"], "p1") + _silver_gold(BQ["production"], "p2")
    # Each warehouse's dbt writes its own target dir under the run's work dir.
    targets = [argv[argv.index("--target-path") + 1] for argv in calls]
    assert targets == [str(tmp_path / "dbt-target" / "development"), str(tmp_path / "dbt-target" / "production")]


def test_a_failed_dbt_run_still_reports_what_it_built(tmp_path, monkeypatch) -> None:
    monkeypatch.setattr(transform, "dbt_project_dir", lambda: tmp_path)
    monkeypatch.setattr(transform, "dbt_executable", lambda: Path("/bin/dbt"))
    ctx = _ctx(tmp_path)

    def failing(argv, **_kw):
        target = Path(argv[argv.index("--target-path") + 1])
        run_results(target, ("hospitalityops-dev.silver_42.built", "success", 3), ("hospitalityops-dev.gold_42.broken", "error", None))
        raise CommandFailed(["dbt"], 1, [])

    ctx.run_command = failing  # type: ignore[method-assign]
    with pytest.raises(CommandFailed):
        transform.run_dbt(ctx)
    assert loaded_tables.tables(ctx) == [
        {"project": "hospitalityops-dev", "dataset": "silver_42", "table": "built", "rows": 3, "kind": "silver"}
    ]


def test_transform_only_reports_what_dbt_built(tmp_path, fake_dbt) -> None:
    run_command, _ = fake_dbt
    for connector in (PepConnector(), PepEmailConnector()):
        ctx = _ctx(tmp_path)
        ctx.params["transform_only"] = True
        ctx.run_command = run_command  # type: ignore[method-assign]
        connector.run(ctx)
        assert loaded_tables.tables(ctx) == _silver_gold(BQ["development"], "p1")


class _Batch:
    def __init__(self, stream: str, rows: int) -> None:
        self.stream = stream
        self.rows = rows
        self.staging_csv = Path(f"/tmp/{stream}.csv")
        self.files: list = []


def test_each_bronze_load_is_reported_with_its_rows(tmp_path, monkeypatch) -> None:
    ctx = _ctx(tmp_path, environments=["development", "production"])
    failing = "occupancy_forecast"

    def load_bronze(csv, *, project, org_id, slug, run_id, stream):
        if stream == failing and project == "hospitalityops":
            raise RuntimeError("boom")
        bronze = f"{project}.bronze_{org_id}.pep__{stream}_{slug}"
        return BronzeLoad(staging=f"{bronze}__staging", bronze=bronze, staged_rows=7, merged_rows=5)

    monkeypatch.setattr(connector_module, "load_bronze", load_bronze)
    prepared = PreparedRun(batches={"reservations": _Batch("reservations", 7), failing: _Batch(failing, 7)})  # type: ignore[dict-item]
    _, failed = connector_module._load(ctx, prepared)

    assert failed == {failing}
    assert loaded_tables.tables(ctx) == [
        {"project": "hospitalityops-dev", "dataset": "bronze_42", "table": "pep__reservations_c1", "rows": 5, "kind": "bronze"},
        {"project": "hospitalityops", "dataset": "bronze_42", "table": "pep__reservations_c1", "rows": 5, "kind": "bronze"},
        # A stream that loaded into one warehouse and failed in the other lists the one it wrote.
        {"project": "hospitalityops-dev", "dataset": "bronze_42", "table": f"pep__{failing}_c1", "rows": 5, "kind": "bronze"},
    ]
