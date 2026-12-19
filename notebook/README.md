# notebook/ - teaching notebook

`Banking_CRAG_EURI_Qdrant.ipynb` builds the CRAG pipeline step by step and, in section 19, writes the
Streamlit app files. The maintained copies of those files live in `../app/` (identical content).

```
cp .env.example .env      # next to the notebook; fill in your keys (Windows: copy .env.example .env)
jupyter lab               # then run the notebook top to bottom; restart the kernel after section 1
```

Running section 19 here writes `crag_pipeline.py` / `streamlit_app.py` into this folder; they are
git-ignored so the repo keeps a single copy in `app/`.
