# app/ - Banking CRAG Streamlit app

`crag_pipeline.py` and `streamlit_app.py` are **exactly** what the notebook's section 19 writes
(`notebook/Banking_CRAG_EURI_Qdrant.ipynb`). Change the notebook first, re-run its two `%%writefile`
cells, copy the files here, and run `pytest`: `tests/test_notebook_parity.py` checks they match.

```
pip install -r requirements-dev.txt
cp .env.example .env              # fill in your keys (Windows: copy .env.example .env)
streamlit run streamlit_app.py    # development server on http://localhost:8501
pytest                            # offline tests (stand-in models, in-memory Qdrant, no keys)
```

In production (EC2) the same files run as the `banking-crag` systemd service on port 80; see `../deployment/`.
