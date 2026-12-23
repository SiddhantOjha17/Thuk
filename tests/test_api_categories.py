"""Tests for category management: seeded defaults, add/rename/delete, and guards."""

import pytest

pytestmark = pytest.mark.asyncio


async def _register_and_auth(client, email="categories@example.com"):
    resp = await client.post(
        "/auth/register",
        json={"name": "Test User", "email": email, "password": "password123"},
    )
    token = resp.json()["access_token"]
    return {"Authorization": f"Bearer {token}"}


async def test_new_user_gets_seeded_default_categories(client):
    headers = await _register_and_auth(client)
    resp = await client.get("/api/categories", headers=headers)
    assert resp.status_code == 200
    cats = resp.json()
    assert len(cats) == 7
    assert all(c["is_default"] for c in cats)


async def test_create_category(client):
    headers = await _register_and_auth(client, email="createcat@example.com")
    resp = await client.post(
        "/api/categories", json={"name": "gym", "color": "#6366F1"}, headers=headers
    )
    assert resp.status_code == 201
    assert resp.json()["name"] == "Gym"  # title-cased
    assert resp.json()["is_default"] is False


async def test_create_duplicate_category_rejected(client):
    headers = await _register_and_auth(client, email="dupecat@example.com")
    await client.post("/api/categories", json={"name": "Gym"}, headers=headers)
    resp = await client.post("/api/categories", json={"name": "gym"}, headers=headers)
    assert resp.status_code == 409


async def test_rename_and_recolor_category(client):
    headers = await _register_and_auth(client, email="renamecat@example.com")
    create = await client.post("/api/categories", json={"name": "Gym"}, headers=headers)
    cat_id = create.json()["id"]

    resp = await client.put(
        f"/api/categories/{cat_id}",
        json={"name": "Fitness", "color": "#EF4444"},
        headers=headers,
    )
    assert resp.status_code == 200
    assert resp.json()["name"] == "Fitness"
    assert resp.json()["color"] == "#EF4444"


async def test_can_rename_default_category(client):
    headers = await _register_and_auth(client, email="renamedefault@example.com")
    cats = (await client.get("/api/categories", headers=headers)).json()
    default_cat = next(c for c in cats if c["is_default"])

    resp = await client.put(
        f"/api/categories/{default_cat['id']}", json={"name": "Renamed"}, headers=headers
    )
    assert resp.status_code == 200
    assert resp.json()["name"] == "Renamed"


async def test_cannot_delete_default_category(client):
    headers = await _register_and_auth(client, email="deletedefault@example.com")
    cats = (await client.get("/api/categories", headers=headers)).json()
    default_cat = next(c for c in cats if c["is_default"])

    resp = await client.delete(f"/api/categories/{default_cat['id']}", headers=headers)
    assert resp.status_code == 403


async def test_delete_custom_category(client):
    headers = await _register_and_auth(client, email="deletecustom@example.com")
    create = await client.post("/api/categories", json={"name": "Gym"}, headers=headers)
    cat_id = create.json()["id"]

    resp = await client.delete(f"/api/categories/{cat_id}", headers=headers)
    assert resp.status_code == 204


async def test_cannot_modify_another_users_category(client):
    headers_a = await _register_and_auth(client, email="catowner@example.com")
    headers_b = await _register_and_auth(client, email="catintruder@example.com")
    create = await client.post("/api/categories", json={"name": "Gym"}, headers=headers_a)
    cat_id = create.json()["id"]

    update = await client.put(f"/api/categories/{cat_id}", json={"name": "Hacked"}, headers=headers_b)
    assert update.status_code == 404

    delete = await client.delete(f"/api/categories/{cat_id}", headers=headers_b)
    assert delete.status_code == 404
