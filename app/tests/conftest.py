import os
import sys
from pathlib import Path

APP_DIR = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(APP_DIR), str(APP_DIR / "tests")]

# Offline test environment. Set BEFORE crag_pipeline is imported: load_dotenv() never
# overrides variables that already exist, so a developer's app/.env can't leak in.
os.environ.update({
    "EURI_API_KEY": "stub",
    "QDRANT_URL": "",              # in-memory Qdrant
    "QDRANT_API_KEY": "",
    "QDRANT_COLLECTION": "test_banking_crag",
    "LANGSMITH_TRACING": "false",  # never send test traces
})
