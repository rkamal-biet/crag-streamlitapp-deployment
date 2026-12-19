"""Live production check: runs real questions through the deployed app code.

Uses app/.env, so it calls the real EURI models, Qdrant Cloud and (if enabled) LangSmith.
Run from the app folder with the project's virtual environment:

    cd ~/banking-crag/app && ../.venv/bin/python ../deployment/ec2/smoke_test.py          # 1 question
    cd ~/banking-crag/app && ../.venv/bin/python ../deployment/ec2/smoke_test.py --full   # notebook's 3 tests
"""
import asyncio
import os
import sys
import time

sys.path.insert(0, os.getcwd())          # import the app's crag_pipeline from the app folder
import crag_pipeline as crag            # noqa: E402

QUICK = [("I lost my ATM card. What should I do?", "evidence")]
FULL = QUICK + [
    ("Money went from my account but shopkeeper did not get it.", "evidence"),
    ("What is the weather forecast for Bengaluru tomorrow?", "no-evidence"),
]


def main() -> int:
    cases = FULL if "--full" in sys.argv else QUICK
    print(f"Vector DB: {'Qdrant Cloud' if crag.QDRANT_URL else 'in-memory'} | LangSmith: {crag.tracing_label()}")
    started = time.time()
    crag.get_pipeline()                  # connects to EURI + Qdrant and syncs the collection
    print(f"Pipeline ready in {time.time() - started:.1f}s")

    failures, last_run_id = 0, None
    for question, expect in cases:
        t0 = time.time()
        r, run_id = crag.run_crag(question, source="deploy-smoke-test")
        last_run_id = run_id or last_run_id
        docs = [d.metadata["doc_id"] for d in r.get("relevant_documents", [])]
        ok = (r["retry_count"] <= r["max_retries"]
              and sum(s.startswith("Retrieve") for s in r["route_taken"]) == r["retry_count"] + 1
              and bool(docs) == (expect == "evidence"))
        failures += not ok
        print(f"{'PASS' if ok else 'FAIL'}  {question}\n      retries={r['retry_count']}/{r['max_retries']} "
              f"relevant={docs} supported={r.get('answer_supported')} ({time.time() - t0:.1f}s)")

    if crag.TRACING_ON and last_run_id:
        try:
            print("LangSmith trace:", asyncio.run(crag.langsmith_trace_url(last_run_id, attempts=10)))
        except Exception as e:
            failures += 1
            print("FAIL  LangSmith trace not found:", e)

    print("Smoke test passed." if not failures else f"Smoke test: {failures} check(s) failed.")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
