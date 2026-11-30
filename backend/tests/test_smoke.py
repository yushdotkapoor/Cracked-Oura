def test_schema_endpoint_lists_domains(client):
    res = client.get("/api/schema")
    assert res.status_code == 200
    body = res.json()
    assert "sleep" in body and "activity" in body


def test_query_on_empty_database_returns_empty_list(client):
    res = client.get("/api/query", params={"path": "sleep.score"})
    assert res.status_code == 200
    assert res.json() == []


def test_data_dir_override_is_used(data_dir):
    from backend.src.database import DB_PATH

    assert DB_PATH.startswith(data_dir)
