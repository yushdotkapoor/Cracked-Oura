import logging
import os
import sqlite3
from datetime import date
from pathlib import Path
from typing import Any, Dict, List

from langchain_community.agent_toolkits.sql.base import create_sql_agent
from langchain_community.utilities.sql_database import SQLDatabase
from langchain_ollama import ChatOllama
from sqlalchemy import create_engine
from sqlalchemy.engine import Engine
from sqlalchemy.pool import NullPool

from backend.src.config import config_manager
from backend.src.database import DB_PATH

logger = logging.getLogger("DataAnalyst")

# Statements the advisor's connection may run. `mode=ro` alone is not enough:
# ATTACH can re-open the same file read-write (and VACUUM INTO / ATTACH can
# create files anywhere), so everything outside plain reads is denied.
_ALLOWED_ACTIONS = {
    sqlite3.SQLITE_SELECT,
    sqlite3.SQLITE_READ,
    sqlite3.SQLITE_FUNCTION,
    getattr(sqlite3, "SQLITE_RECURSIVE", 33),
    sqlite3.SQLITE_TRANSACTION,
    getattr(sqlite3, "SQLITE_SAVEPOINT", 32),
}
# Schema introspection pragmas (SQLAlchemy reflection and the SQL agent use these).
_INTROSPECTION_PRAGMAS = {
    "table_info",
    "table_xinfo",
    "table_list",
    "index_list",
    "index_info",
    "index_xinfo",
    "foreign_key_list",
    "database_list",
}
# Settings that may be read (`PRAGMA name`) but never assigned (`PRAGMA name = x`).
_READABLE_PRAGMAS = {"read_uncommitted", "encoding", "user_version", "schema_version"}


def _read_only_authorizer(action, arg1, arg2, db_name, trigger_name):
    if action in _ALLOWED_ACTIONS:
        return sqlite3.SQLITE_OK
    if action == sqlite3.SQLITE_PRAGMA:
        pragma = (arg1 or "").lower()
        if pragma in _INTROSPECTION_PRAGMAS:
            return sqlite3.SQLITE_OK
        if pragma in _READABLE_PRAGMAS and arg2 is None:
            return sqlite3.SQLITE_OK
    return sqlite3.SQLITE_DENY


def _connect_read_only(db_path: str) -> sqlite3.Connection:
    """Opens the health database so that no statement can change any file."""
    uri = Path(db_path).resolve().as_uri() + "?mode=ro"
    conn = sqlite3.connect(uri, uri=True, check_same_thread=False)
    conn.set_authorizer(_read_only_authorizer)
    return conn


def create_read_only_engine(db_path: str = DB_PATH) -> Engine:
    """SQLAlchemy engine over a read-only, statement-restricted SQLite connection."""
    if not os.path.exists(db_path):
        raise RuntimeError(
            "No health data found yet. Sync or import your Oura data first."
        )
    return create_engine(
        f"sqlite:///{db_path}",
        creator=lambda: _connect_read_only(db_path),
        poolclass=NullPool,
    )


class DataAnalyst:
    def __init__(self):
        cfg = config_manager.get_config()

        # 1. Initialize LLM (no stdout callbacks: they would echo health data
        # into the console and the log file).
        self.llm = ChatOllama(
            base_url=cfg.get("llm_host", "http://localhost:11434"),
            model=cfg.get("llm_model", "llama3.1"),
            temperature=0,
        )

        # 2. Initialize Database (read-only: the agent can query, never modify)
        self.db_path = DB_PATH
        self.db = SQLDatabase(create_read_only_engine(self.db_path))

        # 3. Initialize Tools
        # Python tools removed by user request
        self.python_tool = None

        # 4. System Prompt
        today = date.today().strftime("%Y-%m-%d")

        self.system_message = f"""You are an expert Oura Ring Data Analyst.
You have access to a SQLite database with tables: sleep, activity, readiness, resilience, sleep_session, etc.

CRITICAL RULES:
1. **SQLite Only**: Use `strftime('%Y-%m-%d', day)` for dates.
2. **Ambiguous Columns**: ALWAYS use table prefixes (e.g., `sleep.score`, `activity.steps`).
3. **Data Truth**: Trust the data. If it says 0, it is 0.
4. **Date Handling**: Today is {today}.
5. **No Hallucination**: Do not output 'Action:' and 'Final Answer:' in the same response.


FORMAT INSTRUCTIONS:
Question: input question
Thought: thought
Action: [sql_db_query, sql_db_schema, sql_db_list_tables, sql_db_query_checker]
Action Input: input
Observation: result
...
Final Answer: answer
"""  # noqa: E501

    def chat(self, history: List[Dict[str, str]]) -> Dict[str, Any]:
        """
        Invokes the LangChain SQL Agent.
        """
        user_query = history[-1]["content"] if history else ""
        thoughts = []

        try:
            agent_executor = create_sql_agent(
                llm=self.llm,
                db=self.db,
                extra_tools=[],
                agent_type="zero-shot-react-description",
                verbose=False,
                prefix=self.system_message,
                agent_executor_kwargs={"handle_parsing_errors": True, "return_intermediate_steps": True},
            )

            response = agent_executor.invoke(
                {"input": user_query},
                return_only_outputs=False,
            )

            # Parse Intermediate Steps
            steps = response.get("intermediate_steps", [])
            for i, (action, observation) in enumerate(steps):
                thoughts.append(
                    {
                        "step": i * 2 + 1,
                        "type": "tool_call",
                        "tool": action.tool,
                        "params": action.tool_input,
                        "content": action.log,
                    }
                )
                thoughts.append(
                    {
                        "step": i * 2 + 2,
                        "type": "tool_result",
                        "content": str(observation),
                    }
                )

            final_answer = response.get("output", "I couldn't generate an answer.")

            return {"response": final_answer, "thoughts": thoughts}

        except Exception as e:
            logger.error(f"Agent error: {type(e).__name__}")
            return {
                "response": f"I encountered an error: {str(e)}",
                "thoughts": thoughts
                + [{"step": 99, "type": "error", "content": str(e)}],
            }
