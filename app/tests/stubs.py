"""Offline stand-ins for the EURI models so tests need no API keys or network.

install(crag_pipeline) swaps the app's make_llm / make_embeddings for these stubs.
"""
import math

from langchain_core.embeddings import Embeddings
from langchain_core.messages import AIMessage
from langchain_core.runnables import RunnableLambda

VOCAB = ["upi", "card", "debit", "loan", "kyc", "neft", "deposit", "savings", "credit",
         "weather", "beneficiary", "block", "balance"]


class StubEmbeddings(Embeddings):
    """Keyword-count vectors: texts sharing banking words end up close together."""

    def __init__(self, dim):
        self.dim = dim

    def _vector(self, text):
        text = text.lower().replace("atm", "debit card")
        v = [text.count(w) + 0.001 for w in VOCAB] + [0.0] * (self.dim - len(VOCAB))
        n = math.sqrt(sum(x * x for x in v))
        return [x / n for x in v]

    def embed_documents(self, texts):
        return [self._vector(t) for t in texts]

    def embed_query(self, text):
        # Make the informal "shopkeeper" wording retrieve the WRONG policies first,
        # so the CRAG rewrite path is exercised (like a weak real-world embedding match).
        if "shopkeeper" in text.lower():
            text = "loan kyc neft credit deposit savings"
        return self._vector(text)


def _llm(prompt_value):
    if isinstance(prompt_value, str):
        return AIMessage("ready")
    system, human = (m.content for m in prompt_value.to_messages())
    question = human.split("\n")[0].lower()
    if "evaluate retrieval" in system:
        document = human.split("Document:", 1)[1]
        relevant = ((("atm" in question or "debit card" in question) and "Debit Card" in document)
                    or ("shopkeeper" in question and "UPI" in document)
                    or ("minimum balance" in question and "Savings" in document))
        return AIMessage("**Relevant**" if relevant else "irrelevant.")
    if "Rewrite" in system:
        if "shopkeeper" in question:
            return AIMessage("UPI payment dispute amount debited beneficiary not credited")
        return AIMessage("weather forecast Bengaluru")
    if "Check if" in system:
        return AIMessage("SUPPORTED.")
    return AIMessage("Block the card via official channels [BANK-004]. These are illustrative demo policies.")


def install(crag):
    crag.make_llm = lambda: RunnableLambda(_llm).with_config(run_name="StubChat")
    crag.make_embeddings = lambda: StubEmbeddings(crag.EMBEDDING_DIM)
    crag.get_pipeline.cache_clear()
