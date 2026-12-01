#!/usr/bin/env python3
"""Generate and persist the daily English Junior IT Telegram digest."""

import argparse
import base64
import datetime
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request


def sql_text_expr(value: str | None) -> str:
    """Encode an optional Python string into a SQL expression immune to quoting issues."""
    if value is None:
        return "NULL"
    cleaned = value.replace("\x00", "")
    encoded = base64.b64encode(cleaned.encode("utf-8")).decode("ascii")
    return f"convert_from(decode('{encoded}', 'base64'), 'UTF8')"


def run_psql_json(db_container: str, sql: str) -> dict:
    """Execute a SQL query inside the Postgres container and parse a single JSON object row."""
    db_user = os.environ.get("POSTGRES_USER", "jobs")
    db_name = os.environ.get("POSTGRES_DB", "jobs")
    cmd = [
        "docker",
        "exec",
        "-i",
        "-e",
        "PGOPTIONS=-c client_min_messages=warning",
        db_container,
        "psql",
        "-v",
        "ON_ERROR_STOP=1",
        "-At",
        "-U",
        db_user,
        "-d",
        db_name,
    ]
    proc = subprocess.run(cmd, input=sql, text=True, capture_output=True)
    if proc.returncode != 0:
        raise RuntimeError(f"psql failed (exit {proc.returncode}): {proc.stderr.strip()}")
    lines = [line.strip() for line in proc.stdout.splitlines() if line.strip()]
    if not lines:
        raise RuntimeError("psql returned no rows")
    return json.loads(lines[-1])


def call_llm_once(
    base_url: str,
    api_key: str,
    timeout_seconds: float,
    request_body: dict,
) -> tuple[str | None, str | None]:
    """Perform at most one OpenAI-compatible POST /chat/completions call with zero retries."""
    endpoint = f"{base_url.rstrip('/')}/chat/completions"
    headers = {"Content-Type": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"

    payload = json.dumps(request_body, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(endpoint, data=payload, headers=headers, method="POST")

    try:
        with urllib.request.urlopen(req, timeout=timeout_seconds) as resp:
            raw_body = resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as exc:
        detail = ""
        try:
            detail = exc.read().decode("utf-8", errors="replace").strip()[:200]
        except Exception:
            detail = ""
        return None, f"http_{exc.code}" + (f": {detail}" if detail else "")
    except urllib.error.URLError as exc:
        return None, f"url_error: {exc.reason}"
    except TimeoutError:
        return None, "timeout"
    except OSError as exc:
        return None, f"os_error: {exc}"

    try:
        parsed = json.loads(raw_body)
        content = parsed["choices"][0]["message"]["content"]
    except (json.JSONDecodeError, KeyError, IndexError, TypeError) as exc:
        return None, f"invalid_llm_response: {exc}"

    if not isinstance(content, str) or not content.strip():
        return None, "empty_llm_response"
    return content.strip(), None


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Generate and persist the daily English Junior IT digest."
    )
    parser.add_argument(
        "--date",
        help="Target Europe/Rome report date in YYYY-MM-DD format (defaults to yesterday).",
    )
    parser.add_argument(
        "--db-container",
        default=os.environ.get("DIGEST_DB_CONTAINER", "jobs-db"),
        help="PostgreSQL Docker container name (default: jobs-db).",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Print structured JSON result.",
    )
    args = parser.parse_args(argv)
    if args.date is not None:
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", args.date):
            parser.error("--date must be formatted as YYYY-MM-DD")
        try:
            datetime.date.fromisoformat(args.date)
        except ValueError as exc:
            parser.error(f"invalid --date: {exc}")
    if not args.db_container or not args.db_container.strip():
        parser.error("--db-container must be non-empty")
    return args


def generate_digest(
    report_date: str | None,
    db_container: str,
    base_url: str,
    model: str,
    api_key: str,
    timeout_seconds: float,
) -> dict:
    base_url = base_url.strip().rstrip("/")
    model = model.strip()
    llm_configured = bool(base_url and model)
    date_sql = f"DATE '{report_date}'" if report_date else "NULL::DATE"
    endpoint_sql = sql_text_expr(base_url if llm_configured else None)
    model_sql = sql_text_expr(model if llm_configured else None)
    configured_sql = "TRUE" if llm_configured else "FALSE"

    prepare_sql = (
        "SELECT row_to_json(p)::text FROM prepare_daily_junior_it_digest("
        f"{date_sql}, {configured_sql}, {endpoint_sql}, {model_sql}"
        ") p;\n"
    )
    prep = run_psql_json(db_container, prepare_sql)

    result = {
        "report_date": prep["report_date"],
        "already_persisted": prep["already_persisted"],
        "should_call_llm": prep["should_call_llm"],
        "should_deliver": prep["should_deliver"],
        "generation_mode": prep["generation_mode"],
        "fallback_reason": prep["fallback_reason"],
        "llm_call_count": prep["llm_call_count"],
        "delivery_status": prep["delivery_status"],
        "message_text": prep["message_text"],
        "cohort_summary": prep["cohort_summary"],
    }

    if prep["should_call_llm"]:
        if not base_url or not isinstance(prep.get("llm_request_body"), dict):
            candidate_text, llm_error = None, "llm_endpoint_missing"
        else:
            candidate_text, llm_error = call_llm_once(
                base_url=base_url,
                api_key=api_key,
                timeout_seconds=timeout_seconds,
                request_body=prep["llm_request_body"],
            )

        finalize_sql = (
            "SELECT row_to_json(f)::text FROM finalize_daily_junior_it_digest("
            f"DATE '{prep['report_date']}', "
            f"{sql_text_expr(candidate_text)}, "
            f"{sql_text_expr(llm_error)}"
            ") f;\n"
        )
        fin = run_psql_json(db_container, finalize_sql)
        result.update(
            {
                "generation_mode": fin["generation_mode"],
                "fallback_reason": fin["fallback_reason"],
                "llm_call_count": fin["llm_call_count"],
                "delivery_status": fin["delivery_status"],
                "message_text": fin["message_text"],
            }
        )

    return result


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    base_url = os.environ.get("DIGEST_LLM_BASE_URL", "").strip().rstrip("/")
    model = os.environ.get("DIGEST_LLM_MODEL", "").strip()
    api_key = os.environ.get("DIGEST_LLM_API_KEY", "").strip()
    timeout_raw = os.environ.get("DIGEST_LLM_TIMEOUT_SECONDS", "30").strip() or "30"
    try:
        timeout_seconds = float(timeout_raw)
        if timeout_seconds <= 0:
            raise ValueError("timeout must be > 0")
    except ValueError as exc:
        print(f"Invalid DIGEST_LLM_TIMEOUT_SECONDS={timeout_raw!r}: {exc}", file=sys.stderr)
        return 2

    try:
        result = generate_digest(
            report_date=args.date,
            db_container=args.db_container.strip(),
            base_url=base_url,
            model=model,
            api_key=api_key,
            timeout_seconds=timeout_seconds,
        )
    except Exception as exc:
        print(f"Error generating daily digest: {exc}", file=sys.stderr)
        return 1

    if args.json:
        print(json.dumps(result, ensure_ascii=False))
    else:
        print(
            f"Report Date: {result['report_date']}\n"
            f"Generation Mode: {result['generation_mode']}\n"
            f"Fallback Reason: {result['fallback_reason'] or 'none'}\n"
            f"Delivery Status: {result['delivery_status']}\n"
            f"Message:\n{result['message_text']}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
