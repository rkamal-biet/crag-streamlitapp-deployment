"""Banking CRAG pipeline (EURI + Qdrant + LangGraph + LangSmith), packaged for the Streamlit app.

Same logic as the notebook: Retrieve -> Grade -> (Rewrite -> Retrieve)* -> Generate -> Validate.
"""
import asyncio
import operator
import os
import uuid
from functools import lru_cache
from typing import Annotated, Any, Dict, List, Optional, Tuple, TypedDict

from dotenv import load_dotenv
from langchain_core.documents import Document
from langchain_core.output_parsers import StrOutputParser
from langchain_core.prompts import ChatPromptTemplate
from langchain_core.tracers.langchain import wait_for_all_tracers
from langchain_openai import ChatOpenAI, OpenAIEmbeddings
from langchain_qdrant import QdrantVectorStore
from langchain_text_splitters import RecursiveCharacterTextSplitter
from langgraph.graph import END, START, StateGraph
from qdrant_client import QdrantClient, models

load_dotenv()

# ---------------------------------------------------------------- configuration
EURI_API_KEY = os.getenv("EURI_API_KEY")
EURI_BASE_URL = os.getenv("EURI_BASE_URL", "https://api.euron.one/api/v1/euri")
CHAT_MODEL = os.getenv("EURI_CHAT_MODEL", "gpt-5.4-mini")
EMBEDDING_MODEL = os.getenv("EURI_EMBEDDING_MODEL", "gemini-embedding-2-preview")
EMBEDDING_DIM = int(os.getenv("EURI_EMBEDDING_DIMENSION", 768))

QDRANT_URL = os.getenv("QDRANT_URL", "").strip()
QDRANT_API_KEY = os.getenv("QDRANT_API_KEY", "").strip() or None
QDRANT_COLLECTION = os.getenv("QDRANT_COLLECTION", "banking_crag_policies")

TRACING_ON = os.getenv("LANGSMITH_TRACING", "false").strip().lower() == "true"

DEFAULT_MAX_RETRIES = 2
MIN_RELEVANT_DOCS = 1
INSUFFICIENT_EVIDENCE_ANSWER = (
    "I couldn't find this in the bank's policy documents, so I can't answer it reliably. "
    "Please contact the bank through its official channels. (Illustrative demo policies only.)"
)


def check_config() -> Tuple[Optional[str], Optional[dict]]:
    """Fail fast on missing settings. Returns the LangSmith destination (project, address)."""
    if not EURI_API_KEY:
        raise RuntimeError("EURI_API_KEY is not set. Add it to your .env file.")
    if QDRANT_URL and not QDRANT_API_KEY:
        raise RuntimeError("QDRANT_URL is set but QDRANT_API_KEY is missing.")
    if not TRACING_ON:
        return None, None
    if not os.getenv("LANGSMITH_API_KEY"):
        raise RuntimeError("LANGSMITH_TRACING=true but LANGSMITH_API_KEY is missing.")
    from langsmith.address import resolve_destination
    project, address = resolve_destination()  # clear error for a bad/half address or address + project
    # Older langchain-core sends a project name with every run too, and LangSmith rejects
    # "address + session_name" uploads (HTTP 400), so require versions that send the address alone.
    import langchain_core, langsmith
    from packaging.version import Version
    if address and (Version(langchain_core.__version__) < Version("1.6.11")
                    or Version(langsmith.__version__) < Version("0.18.0")):
        raise RuntimeError(
            f"langchain-core {langchain_core.__version__} / langsmith {langsmith.__version__} can't trace to an "
            "agent address. Install langchain-core>=1.6.11 and langsmith>=0.18.0 (pip install -U langchain-core langsmith)."
        )
    return project, address


LS_PROJECT, LS_ADDRESS = check_config()


def tracing_label() -> str:
    if not TRACING_ON:
        return "off"
    if LS_ADDRESS:
        return f"agent '{LS_ADDRESS['id']}' ({LS_ADDRESS['environment'].lower()})"
    return f"project '{LS_PROJECT or 'default'}'"


# ---------------------------------------------------------------- models
def make_llm():
    return ChatOpenAI(model=CHAT_MODEL, api_key=EURI_API_KEY, base_url=EURI_BASE_URL)


def make_embeddings():
    return OpenAIEmbeddings(model=EMBEDDING_MODEL, api_key=EURI_API_KEY, base_url=EURI_BASE_URL,
                            dimensions=EMBEDDING_DIM, check_embedding_ctx_length=False)


# ---------------------------------------------------------------- knowledge base
BANKING_DOCUMENTS = [
    Document(page_content="Savings Account Minimum Balance: The illustrative Classic Savings Account requires an average monthly balance of INR 5,000. A non-maintenance fee may apply if the balance falls below the requirement. Salary accounts may have zero-balance benefits while salary-account conditions remain active.", metadata={"doc_id": "BANK-001", "topic": "savings_account"}),
    Document(page_content="Fixed Deposit: An illustrative fixed deposit can have a tenure from 7 days to 10 years, subject to product rules. Interest depends on the selected tenure and rate on booking date. Premature withdrawal may attract an interest penalty. Confirm current rates and penalties from the bank's current rate card.", metadata={"doc_id": "BANK-002", "topic": "fixed_deposit"}),
    Document(page_content="Personal Loan Eligibility: Eligibility may consider age, income, employment stability, existing obligations, credit history and internal credit policy. Meeting one criterion does not guarantee approval. Final amount, rate and tenure are communicated after assessment.", metadata={"doc_id": "BANK-003", "topic": "personal_loan"}),
    Document(page_content="Lost or Stolen Debit Card: Block a lost or stolen debit card immediately using the official mobile app, internet banking, phone banking or branch. Review recent transactions and report unauthorised activity through official dispute channels. Never share PIN, CVV or OTP.", metadata={"doc_id": "BANK-004", "topic": "debit_card"}),
    Document(page_content="UPI Transaction Dispute: If a UPI payment is pending or money is debited but the beneficiary has not received it, check status in the UPI app and raise a complaint through the app or bank's official support. Keep the transaction reference number and date. Never share UPI PIN or OTP.", metadata={"doc_id": "BANK-005", "topic": "upi_dispute"}),
    Document(page_content="KYC: Individual customers may be asked for officially valid identity and address documents, subject to applicable rules and the bank's current process. The bank may request additional information or periodic updates. Use official bank channels and do not send documents to unverified contacts.", metadata={"doc_id": "BANK-006", "topic": "kyc"}),
    Document(page_content="Credit Card Payment: A statement shows total amount due, minimum amount due and payment due date. Paying only the minimum may cause interest to accrue on the remaining balance. Late fees and finance charges follow the current schedule of charges.", metadata={"doc_id": "BANK-007", "topic": "credit_card"}),
    Document(page_content="NEFT and RTGS: NEFT is an electronic funds transfer system operating in batches at frequent intervals. RTGS is designed for real-time gross settlement and is generally used for high-value transfers. Check current channel limits, charges and processing rules before transfer.", metadata={"doc_id": "BANK-008", "topic": "fund_transfer"}),
]


def build_retriever(embeddings):
    """Create the collection if needed and upsert the policies with stable IDs (safe to re-run)."""
    client = (QdrantClient(url=QDRANT_URL, api_key=QDRANT_API_KEY, timeout=60)
              if QDRANT_URL else QdrantClient(":memory:"))
    if client.collection_exists(QDRANT_COLLECTION):
        if client.get_collection(QDRANT_COLLECTION).config.params.vectors.size != EMBEDDING_DIM:
            client.delete_collection(QDRANT_COLLECTION)
    if not client.collection_exists(QDRANT_COLLECTION):
        client.create_collection(
            collection_name=QDRANT_COLLECTION,
            vectors_config=models.VectorParams(size=EMBEDDING_DIM, distance=models.Distance.COSINE),
        )

    splitter = RecursiveCharacterTextSplitter(chunk_size=450, chunk_overlap=50)
    chunks, ids = [], []
    for doc in BANKING_DOCUMENTS:
        for i, chunk in enumerate(splitter.split_documents([doc])):
            chunk.metadata["chunk_index"] = i
            chunks.append(chunk)
            ids.append(str(uuid.uuid5(uuid.NAMESPACE_URL, f"{doc.metadata['doc_id']}-{i}")))

    store = QdrantVectorStore(client=client, collection_name=QDRANT_COLLECTION, embedding=embeddings)
    store.add_documents(chunks, ids=ids)
    return store.as_retriever(search_kwargs={"k": 4}).with_config(run_name="qdrant_retriever")


# ---------------------------------------------------------------- state
class CRAGState(TypedDict, total=False):
    question: str
    search_query: str
    documents: List[Document]
    graded_documents: List[Dict[str, Any]]
    relevant_documents: List[Document]
    irrelevant_documents: List[Document]
    retrieval_quality_ok: bool
    retry_count: int
    max_retries: int
    correction_reason: str
    answer: str
    answer_supported: bool
    validation_feedback: str
    route_taken: Annotated[List[str], operator.add]


def clean_label(text: str) -> str:
    return text.strip().strip("*`'\".:, \n").strip()


def format_context(docs: List[Document]) -> str:
    return "\n\n".join(f"[{d.metadata.get('doc_id', 'unknown')}] {d.page_content}" for d in docs)


# ---------------------------------------------------------------- graph
def build_graph(llm, retriever):
    grade_chain = (ChatPromptTemplate.from_messages([
        ("system", "You evaluate retrieval for a fictional bank policy assistant. Is this document useful for answering the question? Reply with exactly relevant or irrelevant."),
        ("human", "Question: {question}\nDocument: {document}"),
    ]) | llm | StrOutputParser()).with_config(run_name="grade_document")

    rewrite_chain = (ChatPromptTemplate.from_messages([
        ("system", "Rewrite the user's question as a better search query for a banking policy knowledge base. Preserve intent, add banking terminology and synonyms. Return only the rewritten query; do not answer."),
        ("human", "Question: {question}\nPrevious query: {search_query}\nReason: {reason}"),
    ]) | llm | StrOutputParser()).with_config(run_name="rewrite_query")

    generate_chain = (ChatPromptTemplate.from_messages([
        ("system", "You are a helpful assistant for a fictional classroom bank. Answer only from supplied context and cite the [doc_id] you used. Do not invent rates, fees, limits or eligibility rules. If evidence is insufficient, say so. State that these are illustrative demo policies."),
        ("human", "Question: {question}\nContext:\n{context}"),
    ]) | llm | StrOutputParser()).with_config(run_name="generate_answer")

    validate_chain = (ChatPromptTemplate.from_messages([
        ("system", "Check if the answer is supported by the supplied context. Reply with exactly SUPPORTED or UNSUPPORTED."),
        ("human", "Question: {question}\nContext: {context}\nAnswer: {answer}"),
    ]) | llm | StrOutputParser()).with_config(run_name="validate_answer")

    def retrieve_node(state: CRAGState):
        query = state.get("search_query") or state["question"]
        return {"documents": retriever.invoke(query), "route_taken": [f"Retrieve: {query}"]}

    def grade_documents_node(state: CRAGState):
        relevant, irrelevant, grades = [], [], []
        for doc in state.get("documents", []):
            raw = clean_label(grade_chain.invoke({"question": state["question"], "document": doc.page_content})).lower()
            label = "relevant" if raw.startswith("relevant") else "irrelevant"
            grades.append({"doc_id": doc.metadata.get("doc_id", "unknown"),
                           "topic": doc.metadata.get("topic", "unknown"), "grade": label})
            (relevant if label == "relevant" else irrelevant).append(doc)
        ok = len(relevant) >= MIN_RELEVANT_DOCS
        return {"graded_documents": grades, "relevant_documents": relevant,
                "irrelevant_documents": irrelevant, "retrieval_quality_ok": ok,
                "correction_reason": "Relevant evidence found." if ok else "No retrieved document was graded relevant.",
                "route_taken": [f"Grade Documents: relevant={len(relevant)}, irrelevant={len(irrelevant)}"]}

    def correct_rewrite_node(state: CRAGState):
        rewritten = rewrite_chain.invoke({
            "question": state["question"],
            "search_query": state.get("search_query", state["question"]),
            "reason": state.get("correction_reason", "Weak retrieval"),
        }).strip()
        attempt = state.get("retry_count", 0) + 1
        return {"search_query": rewritten, "retry_count": attempt,
                "route_taken": [f"Correct/Rewrite attempt {attempt}: {rewritten}"]}

    def generate_node(state: CRAGState):
        docs = state.get("relevant_documents", [])
        if not docs:
            return {"answer": INSUFFICIENT_EVIDENCE_ANSWER, "route_taken": ["Generate: insufficient evidence (no LLM call)"]}
        answer = generate_chain.invoke({"question": state["question"], "context": format_context(docs)})
        return {"answer": answer, "route_taken": ["Generate"]}

    def validate_node(state: CRAGState):
        docs = state.get("relevant_documents", [])
        if not docs:
            return {"answer_supported": False, "validation_feedback": "No relevant evidence was retrieved.",
                    "route_taken": ["Validate: no evidence"]}
        verdict = clean_label(validate_chain.invoke({
            "question": state["question"], "context": format_context(docs), "answer": state["answer"],
        })).upper()
        supported = verdict.startswith("SUPPORTED")
        return {"answer_supported": supported,
                "validation_feedback": "Answer appears supported." if supported else "Answer may contain unsupported claims.",
                "route_taken": [f"Validate: {'SUPPORTED' if supported else 'UNSUPPORTED'}"]}

    def route_after_grading(state: CRAGState) -> str:
        if state.get("retrieval_quality_ok", False):
            return "generate"
        if state.get("retry_count", 0) < state.get("max_retries", DEFAULT_MAX_RETRIES):
            return "correct"
        return "generate"

    graph = StateGraph(CRAGState)
    graph.add_node("retrieve", retrieve_node)
    graph.add_node("grade_documents", grade_documents_node)
    graph.add_node("correct", correct_rewrite_node)
    graph.add_node("generate", generate_node)
    graph.add_node("validate", validate_node)
    graph.add_edge(START, "retrieve")
    graph.add_edge("retrieve", "grade_documents")
    graph.add_conditional_edges("grade_documents", route_after_grading,
                                {"generate": "generate", "correct": "correct"})
    graph.add_edge("correct", "retrieve")
    graph.add_edge("generate", "validate")
    graph.add_edge("validate", END)
    return graph.compile()


@lru_cache(maxsize=1)
def get_pipeline():
    """Build models, index and graph once per process."""
    return build_graph(make_llm(), build_retriever(make_embeddings()))


# ---------------------------------------------------------------- run
def run_crag(question: str, max_retries: int = DEFAULT_MAX_RETRIES, source: str = "streamlit"):
    """Run the CRAG graph. Returns (final_state, trace_run_id or None when tracing is off).

    We choose the root run ID ourselves so we can look the trace up in LangSmith afterwards.
    """
    run_id = uuid.uuid4()
    config = {
        "run_id": run_id,
        "recursion_limit": 10 + 3 * max_retries,
        "run_name": "banking-crag",
        "tags": ["crag", "banking", source],
        "metadata": {"max_retries": max_retries, "chat_model": CHAT_MODEL,
                     "embedding_model": EMBEDDING_MODEL, "vector_db": "qdrant-cloud" if QDRANT_URL else "qdrant-memory"},
    }
    initial_state: CRAGState = {"question": question, "search_query": question,
                                "retry_count": 0, "max_retries": max_retries, "route_taken": []}
    result = get_pipeline().invoke(initial_state, config=config)
    return result, (str(run_id) if TRACING_ON else None)


async def langsmith_trace_url(run_id: str, attempts: int = 10) -> str:
    """Flush traces, confirm the run reached LangSmith, and return its URL (raises if it never arrives)."""
    from langsmith import Client
    wait_for_all_tracers()           # send anything still queued in the background uploader
    client = Client()                # fresh client per call (its async resources are tied to one event loop)
    if LS_ADDRESS:                   # agent address -> the project (session) it is stored in
        project_id = (await client.sessions.resolve(
            kind="AGENT", id=LS_ADDRESS["id"], environment=LS_ADDRESS["environment"])).session_id
    else:
        project_id = str(client.read_project(project_name=LS_PROJECT or "default").id)
    for _ in range(attempts):        # ingestion takes a few seconds
        try:
            await client.runs.retrieve(run_id, project_id=project_id, selects=["ID"])
            break
        except Exception:
            await asyncio.sleep(2)
    else:
        raise RuntimeError(f"Run {run_id} was not found in LangSmith. Tracing is not reaching the server.")
    # For the root run of a trace, trace_id == run_id.
    return (await client.runs.get_url(run_id, project_id=project_id, trace_id=run_id)).url
