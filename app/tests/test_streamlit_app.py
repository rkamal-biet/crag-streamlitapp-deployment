"""Headless UI tests of streamlit_app.py (Streamlit's AppTest) with the offline models."""
from pathlib import Path

import crag_pipeline as crag
import pytest
import streamlit as st
import stubs
from streamlit.testing.v1 import AppTest

APP = str(Path(__file__).resolve().parent.parent / "streamlit_app.py")


@pytest.fixture
def at():
    stubs.install(crag)
    st.cache_resource.clear()
    app = AppTest.from_file(APP, default_timeout=60).run()
    assert not app.exception, app.exception
    return app


def ask(app, question):
    app.text_input(key="question").set_value(question)
    app.button(key="FormSubmitter:ask-Ask").click()
    app.run()
    assert not app.exception, app.exception
    return app


def test_page_loads_with_samples(at):
    assert at.title[0].value == "🏦 Banking CRAG Assistant"
    assert [b.label for b in at.button][:4] == crag_samples()


def crag_samples():
    return ["I lost my ATM card. What should I do?",
            "Money went from my account but shopkeeper did not get it.",
            "What is the minimum balance for a savings account?",
            "What is the weather forecast for Bengaluru tomorrow?"]


def test_grounded_answer(at):
    app = ask(at, "I lost my ATM card. What should I do?")
    assert "Grounded answer" in app.success[0].value
    assert {m.label: m.value for m in app.metric}["Validation"] == "SUPPORTED"


def test_rewrite_shown_in_route(at):
    app = ask(at, "Money went from my account but shopkeeper did not get it.")
    assert {m.label: m.value for m in app.metric}["Query rewrites"] == "1 / 2"
    assert any("Final search query" in c.value for c in app.caption)


def test_out_of_domain_declines(at):
    app = ask(at, "What is the weather forecast for Bengaluru tomorrow?")
    assert "declined" in app.info[0].value


def test_sample_button_fills_question(at):
    at.button[0].click().run()
    assert at.text_input(key="question").value == "I lost my ATM card. What should I do?"
