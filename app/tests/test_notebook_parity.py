"""The app must be exactly what the notebook's section 19 writes (and use the notebook's pins)."""
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
NOTEBOOK = ROOT / "notebook" / "Banking_CRAG_EURI_Qdrant.ipynb"


def _writefile_cells():
    cells = json.loads(NOTEBOOK.read_text(encoding="utf-8"))["cells"]
    out = {}
    for c in cells:
        src = "".join(c["source"])
        if c["cell_type"] == "code" and src.startswith("%%writefile "):
            first, body = src.split("\n", 1)
            out[first.split()[1]] = body
    return out


def test_app_files_match_notebook_exactly():
    cells = _writefile_cells()
    assert set(cells) == {"crag_pipeline.py", "streamlit_app.py"}
    for name, body in cells.items():
        # Running a %%writefile cell in Jupyter writes the cell body plus one final newline.
        written_by_notebook = body + "\n"
        assert (ROOT / "app" / name).read_text(encoding="utf-8") == written_by_notebook, f"app/{name} drifted from the notebook"


def test_requirements_match_notebook_install_cell():
    cells = json.loads(NOTEBOOK.read_text(encoding="utf-8"))["cells"]
    pip = next("".join(c["source"]) for c in cells if "".join(c["source"]).startswith("%pip install"))
    notebook_pins = sorted(p for p in pip.split() if "==" in p)
    lines = (ROOT / "app" / "requirements.txt").read_text().splitlines()
    app_pins = sorted(l.strip() for l in lines if l.strip() and not l.startswith("#"))
    assert app_pins == notebook_pins
