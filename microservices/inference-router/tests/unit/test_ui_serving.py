# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

from __future__ import annotations

from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from src.api.app import create_app
from src.observability import InMemoryTelemetry
from ._api_contract_support import RouterStub, build_router_config


pytestmark = pytest.mark.unit


def _build_fake_ui_dir(tmp_path: Path) -> Path:
    ui_dir = tmp_path / "ui"
    assets_js = ui_dir / "assets" / "js"
    assets_js.mkdir(parents=True)
    (ui_dir / "index.html").write_text(
        "<!doctype html><html><body><div id='app'>Inference Router UI</div></body></html>",
        encoding="utf-8",
    )
    (ui_dir / "favicon.ico").write_bytes(b"ico-bytes")
    (assets_js / "app-abc123.js").write_text("console.log('ok');", encoding="utf-8")
    return ui_dir


def _make_ui_client(ui_dir: Path | None) -> TestClient:
    app = create_app(
        RouterStub(),
        build_router_config(),
        InMemoryTelemetry(),
        ui_dir=ui_dir,
    )
    return TestClient(app)


def test_embedded_ui_serves_index_static_assets_and_spa_fallback(tmp_path: Path) -> None:
    ui_dir = _build_fake_ui_dir(tmp_path)
    client = _make_ui_client(ui_dir)

    root = client.get("/")
    assert root.status_code == 200
    assert "Inference Router UI" in root.text
    assert root.headers["cache-control"] == "no-cache"

    asset = client.get("/assets/js/app-abc123.js")
    assert asset.status_code == 200
    assert asset.text == "console.log('ok');"
    assert "immutable" in asset.headers["cache-control"]

    favicon = client.get("/favicon.ico")
    assert favicon.status_code == 200
    assert favicon.content == b"ico-bytes"
    assert favicon.headers["cache-control"] == "no-cache"

    spa_route = client.get("/providers")
    assert spa_route.status_code == 200
    assert "Inference Router UI" in spa_route.text
    assert spa_route.headers["cache-control"] == "no-cache"

    head_root = client.head("/")
    assert head_root.status_code == 200


def test_embedded_ui_preserves_api_and_rejects_missing_api_or_assets(tmp_path: Path) -> None:
    ui_dir = _build_fake_ui_dir(tmp_path)
    client = _make_ui_client(ui_dir)

    api_info = client.get("/api")
    assert api_info.status_code == 200
    assert api_info.json()["name"] == "Inference Router API"

    health = client.get("/health")
    assert health.status_code == 200
    assert health.json()["status"] == "healthy"

    models = client.get("/v1/models")
    assert models.status_code == 200
    assert models.json()["object"] == "list"

    missing_api = client.get("/v1/does-not-exist")
    assert missing_api.status_code == 404
    assert missing_api.json()["detail"] == "Not Found"

    missing_asset = client.get("/assets/js/missing.js")
    assert missing_asset.status_code == 404

    docs = client.get("/openapi.json")
    assert docs.status_code == 200
    assert docs.json()["info"]["title"] == "Inference Router"


def test_embedded_ui_blocks_path_traversal(tmp_path: Path) -> None:
    ui_dir = _build_fake_ui_dir(tmp_path)
    secret = tmp_path / "secret.txt"
    secret.write_text("top-secret", encoding="utf-8")
    client = _make_ui_client(ui_dir)

    # URL-encoded traversal attempt should never escape ui_dir.
    resp = client.get("/%2e%2e/secret.txt")
    assert resp.status_code == 404
    assert "top-secret" not in resp.text


def test_missing_ui_dir_falls_back_to_api_only_mode(tmp_path: Path) -> None:
    client = _make_ui_client(tmp_path / "nonexistent-ui")

    root = client.get("/")
    assert root.status_code == 200
    assert root.json()["name"] == "Inference Router API"
