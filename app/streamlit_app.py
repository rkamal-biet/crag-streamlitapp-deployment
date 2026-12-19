"""Streamlit UI for the Banking CRAG pipeline. Run with:  streamlit run streamlit_app.py"""
import asyncio

import streamlit as st

st.set_page_config(page_title="Banking CRAG Assistant", page_icon="🏦", layout="wide")

try:
    import crag_pipeline as crag
except Exception as e:  # missing keys / bad LangSmith settings in .env
    st.error(f"Configuration problem: {e}")
    st.stop()

SAMPLE_QUESTIONS = [
    "I lost my ATM card. What should I do?",
    "Money went from my account but shopkeeper did not get it.",
    "What is the minimum balance for a savings account?",
    "What is the weather forecast for Bengaluru tomorrow?",
]


@st.cache_resource(show_spinner="Connecting to EURI and Qdrant, indexing policies…")
def load_pipeline():
    return crag.get_pipeline()


# ---------------------------------------------------------------- sidebar
with st.sidebar:
    st.header("Settings")
    max_retries = st.slider("Max query rewrites", min_value=0, max_value=3, value=crag.DEFAULT_MAX_RETRIES,
                            help="How many times CRAG may rewrite the query before giving up.")
    st.divider()
    st.caption("Pipeline")
    st.markdown(
        f"- **Chat model:** `{crag.CHAT_MODEL}`\n"
        f"- **Embeddings:** `{crag.EMBEDDING_MODEL}` ({crag.EMBEDDING_DIM}d)\n"
        f"- **Vector DB:** {'Qdrant Cloud' if crag.QDRANT_URL else 'in-memory Qdrant'} · `{crag.QDRANT_COLLECTION}`\n"
        f"- **LangSmith:** {crag.tracing_label()}"
    )

# ---------------------------------------------------------------- main
st.title("🏦 Banking CRAG Assistant")
st.caption("Corrective RAG: Retrieve → Grade → Rewrite → Retrieve again → Generate → Validate. "
           "Fictional classroom policies only. Never enter real card numbers, PINs or OTPs.")

try:
    load_pipeline()
except Exception as e:
    st.error(f"Could not start the pipeline: {e}")
    st.stop()

st.write("Try a sample:")
cols = st.columns(len(SAMPLE_QUESTIONS))
for col, sample in zip(cols, SAMPLE_QUESTIONS):
    if col.button(sample, width="stretch"):
        st.session_state["question"] = sample

with st.form("ask"):
    question = st.text_input("Your question", key="question", placeholder="e.g. How do I block my debit card?")
    submitted = st.form_submit_button("Ask", type="primary")

if submitted and question.strip():
    with st.spinner("Running CRAG…"):
        result, run_id = crag.run_crag(question.strip(), max_retries=max_retries)

    # Outcome
    if result.get("answer_supported"):
        st.success("Grounded answer: validated against the retrieved policies.")
    elif result.get("relevant_documents"):
        st.warning("The validator flagged this answer as possibly not fully supported.")
    else:
        st.info("No relevant policy found, so the assistant declined to answer.")

    st.markdown(result["answer"])

    m1, m2, m3 = st.columns(3)
    m1.metric("Query rewrites", f"{result.get('retry_count', 0)} / {result.get('max_retries')}")
    m2.metric("Relevant documents", len(result.get("relevant_documents", [])))
    m3.metric("Validation", "SUPPORTED" if result.get("answer_supported") else "NOT SUPPORTED")

    with st.expander("Pipeline route", expanded=True):
        for i, step in enumerate(result["route_taken"], start=1):
            st.markdown(f"{i}. {step}")
        if result.get("search_query") != result["question"]:
            st.caption(f"Final search query: {result.get('search_query')}")

    with st.expander("Document grades (last retrieval)"):
        st.dataframe(result.get("graded_documents", []), width="stretch", hide_index=True)

    with st.expander("Evidence used"):
        docs = result.get("relevant_documents", [])
        if not docs:
            st.write("None.")
        for d in docs:
            st.markdown(f"**{d.metadata.get('doc_id')}** · {d.metadata.get('topic')}")
            st.write(d.page_content)

    if run_id:
        try:
            with st.spinner("Fetching LangSmith trace link…"):
                url = asyncio.run(crag.langsmith_trace_url(run_id, attempts=5))
            st.link_button("Open trace in LangSmith", url)
        except Exception as e:
            st.caption(f"Traced to LangSmith (run id `{run_id}`), but the link isn't available: {e}")
elif submitted:
    st.warning("Please type a question.")
