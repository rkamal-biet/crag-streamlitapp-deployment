"""CRAG behaviour of the app's pipeline (same checks as the notebook's section 15)."""
import crag_pipeline as crag
import pytest
import stubs


@pytest.fixture(autouse=True)
def offline_models():
    stubs.install(crag)
    yield
    crag.get_pipeline.cache_clear()


def assert_invariants(r):
    assert r["retry_count"] <= r["max_retries"]
    assert sum(s.startswith("Retrieve") for s in r["route_taken"]) == r["retry_count"] + 1
    if r["retry_count"] > 0:
        assert "Grade Documents: relevant=0" in "\n".join(r["route_taken"])
    if r["answer_supported"]:
        assert r["relevant_documents"]


def test_direct_question():
    r, run_id = crag.run_crag("I lost my ATM card. What should I do?")
    assert_invariants(r)
    assert r["retry_count"] == 0 and r["answer_supported"]
    assert any(g["doc_id"] == "BANK-004" and g["grade"] == "relevant" for g in r["graded_documents"])
    assert run_id is None  # tracing is off in tests


def test_informal_wording_is_rewritten():
    r, _ = crag.run_crag("Money went from my account but shopkeeper did not get it.")
    assert_invariants(r)
    assert r["retry_count"] == 1
    assert r["search_query"].startswith("UPI payment dispute")
    assert [d.metadata["doc_id"] for d in r["relevant_documents"]] == ["BANK-005"]


@pytest.mark.parametrize("max_retries", [0, 1, 2])
def test_out_of_domain_hits_retry_limit(max_retries):
    r, _ = crag.run_crag("What is the weather forecast for Bengaluru tomorrow?", max_retries=max_retries)
    assert_invariants(r)
    assert r["retry_count"] == max_retries and not r["relevant_documents"]
    assert r["answer"] == crag.INSUFFICIENT_EVIDENCE_ANSWER


def test_reindexing_does_not_duplicate():
    crag.get_pipeline()
    crag.get_pipeline.cache_clear()
    crag.get_pipeline()          # second start-up upserts the same IDs
    from qdrant_client import QdrantClient  # noqa: F401  (in-memory client lives inside the pipeline)
    r, _ = crag.run_crag("What is the minimum balance for a savings account?")
    assert [d.metadata["doc_id"] for d in r["relevant_documents"]] == ["BANK-001"]
