#!/usr/bin/env python3
"""Deterministic gate plus Gemini Decision 2 routing for box-auto issues.

The CLI reads one issue from a JSON file or from `gh issue view` (read-only),
filters the configured box lanes with hard constraints, and asks
gemini-decision-2 for one typed decision in a single Decisions API request.

Library use:

    from box_auto import (
        DecisionsClient,
        apply_lane_overrides,
        apply_policy,
        build_request,
        evaluate_gate,
        load_lane_catalog,
        parse_issue,
        parse_response,
    )

No GitHub write operation is performed. The API key is read from
GEMINI_API_KEY and never printed or written into the decision artifact.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import math
import os
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.request
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

MODEL = "gemini-decision-2"
DEFAULT_ENDPOINT = "https://generativelanguage.googleapis.com/v1beta/decisions"
DEFAULT_THRESHOLD = 0.70
DEFAULT_TIMEOUT = 60.0
MAX_INPUT_CHARS = 200000

STRATEGIES = ("direct_edit", "plan_then_build", "needs_clarification")
SURFACES = ("box", "cloud", "workstation")

DEFAULT_PEAK_WINDOWS = ({"start": "09:00", "end": "17:00"},)

COMPLEXITY_RUBRIC = (
    "1: trivial change with a clear local edit and no design choices.",
    "2: small change touching a few files with limited tests.",
    "3: moderate change across modules with new tests and some coordination.",
    "4: complex change with cross-cutting behavior, migration, or careful verification.",
    "5: very complex change with broad system impact and high uncertainty.",
)

LANE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
DAY_NAMES = {
    "mon": 0,
    "tue": 1,
    "wed": 2,
    "thu": 3,
    "fri": 4,
    "sat": 5,
    "sun": 6,
}


class BoxAutoError(Exception):
    """Base error with a CLI exit code."""

    def __init__(self, message: str, exit_code: int = 1) -> None:
        super().__init__(message)
        self.exit_code = exit_code


class UsageError(BoxAutoError):
    """Invalid command-line arguments or options."""

    def __init__(self, message: str) -> None:
        super().__init__(message, 2)


class InputError(BoxAutoError):
    """Invalid issue, lane configuration, or policy input."""

    def __init__(self, message: str) -> None:
        super().__init__(message, 2)


class ApiError(BoxAutoError):
    """Decisions API, response parsing, or read-only fetch failure."""

    def __init__(self, message: str) -> None:
        super().__init__(message, 1)


@dataclass(frozen=True)
class PeakWindow:
    start_minute: int
    end_minute: int
    days: frozenset[int] | None = None

    def contains(self, local_now: dt.datetime) -> bool:
        if self.days is not None and local_now.weekday() not in self.days:
            return False
        minute = local_now.hour * 60 + local_now.minute
        if self.start_minute < self.end_minute:
            return self.start_minute <= minute < self.end_minute
        return minute >= self.start_minute or minute < self.end_minute


@dataclass(frozen=True)
class Lane:
    name: str
    strength: int
    description: str
    peak_restricted: bool
    peak_windows: tuple[PeakWindow, ...]
    available: bool
    exhausted: bool
    quota_remaining: float | None
    order: int
    valid_until: dt.date | None = None
    surface: str | None = None


@dataclass(frozen=True)
class LaneCatalog:
    lanes: tuple[Lane, ...]
    timezone: str
    peak_windows: tuple[PeakWindow, ...]


@dataclass(frozen=True)
class IssueComment:
    author: str | None
    body: str
    created_at: str | None


@dataclass(frozen=True)
class Issue:
    title: str
    body: str
    number: int | None
    labels: tuple[str, ...]
    comments: tuple[IssueComment, ...]
    repo: str | None
    url: str | None
    state: str | None
    repo_metadata: Any | None


@dataclass(frozen=True)
class GateResult:
    now_local: dt.datetime
    timezone: str
    forced_lane: str | None
    candidates: tuple[dict[str, Any], ...]
    eligible: tuple[Lane, ...]
    selected: Lane | None
    strongest: Lane
    reason: str | None

    def to_dict(self) -> dict[str, Any]:
        return {
            "now": self.now_local.isoformat(),
            "timezone": self.timezone,
            "forced_lane": self.forced_lane,
            "candidates": [dict(item) for item in self.candidates],
            "eligible_lanes": [lane.name for lane in self.eligible],
            "selected_lane": self.selected.name if self.selected is not None else None,
            "lane_choice_skipped": self.selected is not None,
            "reason": self.reason,
        }


def _json_type_name(value: Any) -> str:
    """Name the JSON type of a decoded value for parse-error diagnostics."""
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "boolean"
    if isinstance(value, (int, float)):
        return "number"
    if isinstance(value, str):
        return "string"
    if isinstance(value, list):
        return "list"
    if isinstance(value, dict):
        return "dict"
    return type(value).__name__


def _parse_number(value: Any, path: str, *, minimum: float | None = None, maximum: float | None = None) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise InputError(f"{path} must be a number (got {_json_type_name(value)})")
    number = float(value)
    if not math.isfinite(number):
        raise InputError(f"{path} must be finite")
    if minimum is not None and number < minimum:
        raise InputError(f"{path} must be at least {minimum:g}")
    if maximum is not None and number > maximum:
        raise InputError(f"{path} must be at most {maximum:g}")
    return number


def _parse_hhmm(value: Any, path: str) -> int:
    if not isinstance(value, str) or not re.fullmatch(r"[0-9]{2}:[0-9]{2}", value):
        raise InputError(f"{path} must use HH:MM; fix: use a 24-hour time such as 09:00")
    hour_text, minute_text = value.split(":", 1)
    hour = int(hour_text)
    minute = int(minute_text)
    if hour > 23 or minute > 59:
        raise InputError(
            f"{path} must be a valid time of day in HH:MM format; "
            "fix: use hours 00 through 23 and minutes 00 through 59"
        )
    return hour * 60 + minute


def _parse_peak_window(item: Any, path: str) -> PeakWindow:
    if not isinstance(item, dict):
        raise InputError(f"{path} must be an object with start and end")
    unknown = set(item) - {"start", "end", "days"}
    if unknown:
        raise InputError(
            f"{path} has unknown keys: {', '.join(sorted(unknown))}; "
            "fix: remove them and use only start, end, or days"
        )
    start = _parse_hhmm(item.get("start"), f"{path}.start")
    end = _parse_hhmm(item.get("end"), f"{path}.end")
    if start == end:
        raise InputError(f"{path}.start and {path}.end must differ")
    days: frozenset[int] | None = None
    if "days" in item:
        raw_days = item["days"]
        if not isinstance(raw_days, list) or not raw_days:
            raise InputError(f"{path}.days must be a non-empty list")
        parsed_days: set[int] = set()
        for raw_day in raw_days:
            if not isinstance(raw_day, str) or raw_day.lower() not in DAY_NAMES:
                raise InputError(f"{path}.days entries must be mon, tue, wed, thu, fri, sat, or sun")
            parsed_days.add(DAY_NAMES[raw_day.lower()])
        days = frozenset(parsed_days)
    return PeakWindow(start, end, days)


def _parse_peak_windows(value: Any, path: str) -> tuple[PeakWindow, ...]:
    if not isinstance(value, list) or not value:
        raise InputError(f"{path} must be a non-empty list")
    return tuple(_parse_peak_window(item, f"{path}[{index}]") for index, item in enumerate(value))


def _parse_valid_until(value: Any, path: str) -> dt.date:
    if not isinstance(value, str) or not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", value):
        raise InputError(
            f"{path} must be a calendar date in YYYY-MM-DD format; "
            "fix: use a real date such as 2026-12-31"
        )
    try:
        return dt.date.fromisoformat(value)
    except ValueError as exc:
        raise InputError(
            f"{path} must be a real calendar date in YYYY-MM-DD format; "
            "fix: use a valid month and day"
        ) from exc


def _load_json_file(path: Path, label: str, *, error_cls: type[BoxAutoError]) -> Any:
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise error_cls(f"{label} is not readable: {path} ({exc})") from exc
    try:
        return json.loads(text)
    except json.JSONDecodeError as exc:
        raise error_cls(
            f"{label} is not valid JSON: {path} "
            f"({exc.msg} at line {exc.lineno}, column {exc.colno})"
        ) from exc


def load_lane_catalog(path: str | Path | None = None, *, timezone_override: str | None = None) -> LaneCatalog:
    """Load and validate a lane catalog from JSON."""
    if path is None:
        raise InputError(
            "lane catalog is required; provide --lanes-file <path> or set "
            "BOX_AUTO_LANES_FILE; see --help"
        )
    try:
        return _load_lane_catalog(path, timezone_override=timezone_override)
    except InputError as exc:
        message = str(exc)
        if "fix:" in message.lower():
            raise
        raise InputError(
            f"{message}; fix: update the lane catalog to satisfy the requirement above"
        ) from exc


def _load_lane_catalog(
    path: str | Path,
    *,
    timezone_override: str | None = None,
) -> LaneCatalog:
    config: dict[str, Any] = {}
    loaded = _load_json_file(Path(path), "lanes file", error_cls=InputError)
    if isinstance(loaded, list):
        raw_lanes = loaded
    elif isinstance(loaded, dict):
        config = loaded
        allowed_top = {"lanes", "timezone", "peak_windows", "_comment", "comment"}
        unknown_top = set(config) - allowed_top
        if unknown_top:
            raise InputError(
                f"lanes file has unknown top-level keys: {', '.join(sorted(unknown_top))}; "
                "fix: remove them and use only lanes, timezone, peak_windows, _comment, or comment"
            )
        raw_lanes = config.get("lanes")
    else:
        raise InputError("lanes file must be a list of lanes or an object with a lanes list")

    if not isinstance(raw_lanes, list) or not raw_lanes:
        raise InputError("lanes must be a non-empty list")

    timezone_name = timezone_override if timezone_override is not None else config.get("timezone", "UTC")
    if not isinstance(timezone_name, str) or not timezone_name:
        raise InputError("timezone must be a non-empty string; fix: use an IANA name such as UTC")
    try:
        ZoneInfo(timezone_name)
    except (ZoneInfoNotFoundError, ValueError) as exc:
        raise InputError(
            f"unknown timezone: {timezone_name}; timezone must be a valid IANA timezone; "
            "fix: use a name such as UTC or America/New_York"
        ) from exc

    global_windows = _parse_peak_windows(
        config.get("peak_windows", list(DEFAULT_PEAK_WINDOWS)), "peak_windows"
    )

    lanes: list[Lane] = []
    seen_names: set[str] = set()
    allowed_lane = {
        "name",
        "strength",
        "description",
        "peak_restricted",
        "off_peak_only",
        "peak_windows",
        "available",
        "exhausted",
        "quota_remaining",
        "valid_until",
        "surface",
        "_comment",
        "comment",
    }
    for index, item in enumerate(raw_lanes):
        path_label = f"lanes[{index}]"
        if not isinstance(item, dict):
            raise InputError(f"{path_label} must be an object")
        unknown = set(item) - allowed_lane
        if unknown:
            raise InputError(
                f"{path_label} has unknown keys: {', '.join(sorted(unknown))}; "
                "fix: remove the unsupported lane keys"
            )
        name = item.get("name")
        if not isinstance(name, str) or not LANE_NAME_RE.fullmatch(name):
            raise InputError(f"{path_label}.name must match [A-Za-z0-9][A-Za-z0-9._-]*")
        if name in seen_names:
            raise InputError(
                f"{path_label}.name has duplicate lane name: {name}; "
                "fix: use a unique lane name"
            )
        seen_names.add(name)

        strength = item.get("strength", 0)
        if isinstance(strength, bool) or not isinstance(strength, int) or strength < 0:
            raise InputError(f"{path_label}.strength must be a non-negative integer")

        description = item.get("description", "")
        if not isinstance(description, str):
            raise InputError(f"{path_label}.description must be a string")
        if not description.strip():
            description = f"Eligible box execution lane {name}."

        if "peak_restricted" in item and "off_peak_only" in item:
            if item["peak_restricted"] != item["off_peak_only"]:
                raise InputError(f"{path_label} sets conflicting peak_restricted and off_peak_only values")
        peak_restricted = item.get("peak_restricted", item.get("off_peak_only", False))
        if not isinstance(peak_restricted, bool):
            raise InputError(f"{path_label}.peak_restricted must be true or false")

        if "peak_windows" in item:
            lane_windows = _parse_peak_windows(item["peak_windows"], f"{path_label}.peak_windows")
        else:
            lane_windows = global_windows

        available = item.get("available", True)
        if not isinstance(available, bool):
            raise InputError(f"{path_label}.available must be true or false")
        exhausted = item.get("exhausted", False)
        if not isinstance(exhausted, bool):
            raise InputError(f"{path_label}.exhausted must be true or false")
        quota_remaining = item.get("quota_remaining")
        if quota_remaining is not None:
            quota_remaining = _parse_number(quota_remaining, f"{path_label}.quota_remaining")

        valid_until = (
            _parse_valid_until(item["valid_until"], f"{path_label}.valid_until")
            if "valid_until" in item
            else None
        )
        surface = item.get("surface")
        if "surface" in item and (not isinstance(surface, str) or surface not in SURFACES):
            raise InputError(
                f"{path_label}.surface must be one of box, cloud, workstation; "
                "fix: use box, cloud, or workstation"
            )

        lanes.append(
            Lane(
                name=name,
                strength=strength,
                description=description,
                peak_restricted=peak_restricted,
                peak_windows=lane_windows,
                available=available,
                exhausted=exhausted,
                quota_remaining=quota_remaining,
                order=index,
                valid_until=valid_until,
                surface=surface,
            )
        )

    return LaneCatalog(lanes=tuple(lanes), timezone=timezone_name, peak_windows=global_windows)


def apply_lane_overrides(
    catalog: LaneCatalog,
    availability_specs: Sequence[str] = (),
    quota_specs: Sequence[str] = (),
) -> LaneCatalog:
    """Apply repeated --availability LANE=STATE and --quota LANE=NUMBER flags."""
    lanes_by_name = {lane.name: lane for lane in catalog.lanes}

    for spec in availability_specs:
        if "=" not in spec:
            raise UsageError(f"--availability must be LANE=available|exhausted|unavailable (got {spec})")
        lane_name, state = spec.split("=", 1)
        if lane_name not in lanes_by_name:
            raise UsageError(f"--availability names an unknown lane: {lane_name}")
        if state == "available":
            lanes_by_name[lane_name] = replace(lanes_by_name[lane_name], available=True, exhausted=False)
        elif state == "exhausted":
            lanes_by_name[lane_name] = replace(lanes_by_name[lane_name], available=True, exhausted=True)
        elif state == "unavailable":
            lanes_by_name[lane_name] = replace(lanes_by_name[lane_name], available=False, exhausted=False)
        else:
            raise UsageError(
                f"--availability state must be available, exhausted, or unavailable (got {state})"
            )

    for spec in quota_specs:
        if "=" not in spec:
            raise UsageError(f"--quota must be LANE=NUMBER (got {spec})")
        lane_name, raw_value = spec.split("=", 1)
        if lane_name not in lanes_by_name:
            raise UsageError(f"--quota names an unknown lane: {lane_name}")
        try:
            value = float(raw_value)
        except ValueError as exc:
            raise UsageError(f"--quota value must be a number (got {raw_value})") from exc
        if not math.isfinite(value):
            raise UsageError(f"--quota value must be finite (got {raw_value})")
        lanes_by_name[lane_name] = replace(lanes_by_name[lane_name], quota_remaining=value)

    return LaneCatalog(
        lanes=tuple(lanes_by_name[lane.name] for lane in catalog.lanes),
        timezone=catalog.timezone,
        peak_windows=catalog.peak_windows,
    )


def parse_now(value: str | None, timezone_name: str) -> dt.datetime:
    """Parse an ISO timestamp for the gate clock. Naive values use the catalog timezone."""
    if value is None:
        return dt.datetime.now(dt.timezone.utc)
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(text)
    except ValueError as exc:
        raise UsageError(f"--now must be an ISO-8601 timestamp (got {value})") from exc
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=ZoneInfo(timezone_name))
    return parsed


def evaluate_gate(
    catalog: LaneCatalog,
    now: dt.datetime,
    *,
    forced_lane: str | None = None,
    surface: str = "box",
) -> GateResult:
    """Apply hard constraints: availability, quota, timing, surface, and optional force."""
    if surface not in SURFACES:
        raise UsageError(f"--surface must be one of {', '.join(SURFACES)}")
    zone = ZoneInfo(catalog.timezone)
    local_now = now.astimezone(zone) if now.tzinfo is not None else now.replace(tzinfo=zone)
    if forced_lane is not None and forced_lane not in {lane.name for lane in catalog.lanes}:
        raise UsageError(f"--force-lane names an unknown lane: {forced_lane}")

    candidates: list[dict[str, Any]] = []
    eligible: list[Lane] = []
    for lane in catalog.lanes:
        reasons: list[str] = []
        if not lane.available:
            reasons.append("unavailable")
        if lane.exhausted:
            reasons.append("exhausted")
        if lane.quota_remaining is not None and lane.quota_remaining <= 0:
            reasons.append("quota_exhausted")
        if lane.valid_until is not None and local_now.date() > lane.valid_until:
            reasons.append("expired")
        if lane.surface is not None and lane.surface != surface:
            reasons.append("surface_mismatch")
        if lane.peak_restricted and any(window.contains(local_now) for window in lane.peak_windows):
            reasons.append("peak_restricted")
        is_eligible = not reasons
        if is_eligible:
            eligible.append(lane)
        candidates.append(
            {
                "name": lane.name,
                "strength": lane.strength,
                "eligible": is_eligible,
                "reasons": reasons,
            }
        )

    if not eligible:
        details = "; ".join(
            f"{item['name']}: {', '.join(item['reasons'])}" for item in candidates
        )
        raise InputError(f"no eligible box lane: {details}")

    selected: Lane | None = None
    reason: str | None = None
    if forced_lane is not None:
        forced = next((lane for lane in eligible if lane.name == forced_lane), None)
        if forced is None:
            candidate = next(item for item in candidates if item["name"] == forced_lane)
            raise InputError(
                f"forced lane {forced_lane} is not eligible: {', '.join(candidate['reasons'])}"
            )
        selected = forced
        reason = f"forced lane {forced.name}"
    elif len(eligible) == 1:
        selected = eligible[0]
        reason = "only one eligible lane"

    strongest = sorted(eligible, key=lambda lane: (-lane.strength, lane.order))[0]
    return GateResult(
        now_local=local_now,
        timezone=catalog.timezone,
        forced_lane=forced_lane,
        candidates=tuple(candidates),
        eligible=tuple(eligible),
        selected=selected,
        strongest=strongest,
        reason=reason,
    )


def _parse_issue_comment(item: Any, index: int) -> IssueComment:
    if isinstance(item, str):
        return IssueComment(author=None, body=item, created_at=None)
    if not isinstance(item, dict):
        raise InputError(f"issue comments[{index}] must be a string or an object")
    body = item.get("body")
    if body is None:
        body = ""
    if not isinstance(body, str):
        raise InputError(f"issue comments[{index}].body must be a string")
    author_value = item.get("author")
    author: str | None = None
    if isinstance(author_value, str):
        author = author_value
    elif isinstance(author_value, dict):
        login = author_value.get("login")
        if isinstance(login, str):
            author = login
    created_value = item.get("createdAt", item.get("created_at"))
    created_at = created_value if isinstance(created_value, str) else None
    return IssueComment(author=author, body=body, created_at=created_at)


def _parse_issue_label(item: Any, index: int) -> str:
    if isinstance(item, str) and item.strip():
        return item
    if isinstance(item, dict):
        name = item.get("name")
        if isinstance(name, str) and name.strip():
            return name
    raise InputError(f"issue labels[{index}] must be a non-empty string or an object with name")


def parse_issue(data: Any, *, repo: str | None = None) -> Issue:
    """Validate and normalize an issue JSON object from a file or gh issue view."""
    if not isinstance(data, dict):
        raise InputError("issue JSON must be an object")
    title = data.get("title")
    if not isinstance(title, str) or not title.strip():
        raise InputError("issue title must be a non-empty string")
    if "body" not in data:
        raise InputError("issue body is required (use an empty string when the issue has no body)")
    body = data.get("body")
    if body is None:
        body = ""
    if not isinstance(body, str):
        raise InputError("issue body must be a string")

    raw_number = data.get("number")
    number: int | None = None
    if raw_number is not None:
        if isinstance(raw_number, bool) or not isinstance(raw_number, int) or raw_number <= 0:
            raise InputError("issue number must be a positive integer")
        number = raw_number

    raw_labels = data.get("labels", [])
    if not isinstance(raw_labels, list):
        raise InputError("issue labels must be a list")
    labels = tuple(_parse_issue_label(item, index) for index, item in enumerate(raw_labels))

    raw_comments = data.get("comments", [])
    if not isinstance(raw_comments, list):
        raise InputError("issue comments must be a list")
    comments = tuple(_parse_issue_comment(item, index) for index, item in enumerate(raw_comments))

    repo_value = repo
    if repo_value is None:
        candidate_repo = data.get("repo")
        if isinstance(candidate_repo, str):
            repo_value = candidate_repo
    repository_value = data.get("repository")
    if repo_value is None:
        if isinstance(repository_value, str):
            repo_value = repository_value
        elif isinstance(repository_value, dict):
            for key in ("full_name", "name_with_owner", "nameWithOwner"):
                candidate = repository_value.get(key)
                if isinstance(candidate, str):
                    repo_value = candidate
                    break
    if repo_value is not None:
        if not isinstance(repo_value, str) or not REPO_RE.fullmatch(repo_value):
            raise InputError("issue repository must be owner/repo")

    repo_metadata = data.get("repo_metadata", data.get("repository_metadata"))
    if repo_metadata is None and isinstance(repository_value, dict):
        repo_metadata = repository_value
    if repo_metadata is not None and not isinstance(repo_metadata, (dict, str)):
        raise InputError("issue repo metadata must be an object or a string")

    url = data.get("url")
    if url is not None and not isinstance(url, str):
        raise InputError("issue url must be a string")
    state = data.get("state")
    if state is not None and not isinstance(state, str):
        raise InputError("issue state must be a string")

    return Issue(
        title=title,
        body=body,
        number=number,
        labels=labels,
        comments=comments,
        repo=repo_value,
        url=url,
        state=state,
        repo_metadata=repo_metadata,
    )


def fetch_issue(repo: str, number: int, *, env: Mapping[str, str] | None = None) -> Issue:
    """Read one issue with `gh issue view`. This function never edits GitHub."""
    if not isinstance(repo, str) or not REPO_RE.fullmatch(repo):
        raise UsageError("--repo must be owner/repo")
    if number <= 0:
        raise UsageError("--issue must be a positive integer")
    effective_env = dict(os.environ) if env is None else dict(env)
    gh_path = shutil.which("gh", path=effective_env.get("PATH"))
    if gh_path is None:
        raise ApiError("missing required command: gh")
    argv = [
        gh_path,
        "issue",
        "view",
        str(number),
        "--repo",
        repo,
        "--json",
        "number,title,body,comments,labels,url,state",
    ]
    try:
        completed = subprocess.run(
            argv,
            capture_output=True,
            text=True,
            check=False,
            timeout=30,
            env=effective_env,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ApiError(f"gh issue view failed: {exc}") from exc
    if completed.returncode != 0:
        detail = completed.stderr.strip().splitlines()
        message = detail[-1] if detail else f"exit {completed.returncode}"
        raise ApiError(f"gh issue view failed: {message}")
    try:
        data = json.loads(completed.stdout)
    except json.JSONDecodeError as exc:
        raise ApiError(f"gh issue view returned invalid JSON: {exc.msg}") from exc
    return parse_issue(data, repo=repo)


def issue_input_text(issue: Issue) -> str:
    """Format the issue for the shared Decisions API input field."""
    lines = [f"Title: {issue.title}"]
    if issue.repo is not None:
        lines.append(f"Repository: {issue.repo}")
    if issue.number is not None:
        lines.append(f"Issue: #{issue.number}")
    if issue.labels:
        lines.append(f"Labels: {', '.join(issue.labels)}")
    if issue.state is not None:
        lines.append(f"State: {issue.state}")
    if issue.url is not None:
        lines.append(f"URL: {issue.url}")
    if issue.repo_metadata is not None:
        metadata = issue.repo_metadata
        if isinstance(metadata, dict):
            metadata = json.dumps(metadata, indent=2, sort_keys=True)
        lines.extend(["", "Repository metadata:", metadata])
    lines.extend(["", "Body:", issue.body])
    if issue.comments:
        lines.extend(["", "Comments:"])
        for index, comment in enumerate(issue.comments, start=1):
            header = f"- Comment {index}"
            if comment.author:
                header += f" by {comment.author}"
            if comment.created_at:
                header += f" at {comment.created_at}"
            lines.append(header)
            lines.append(comment.body)
    text = "\n".join(lines)
    if len(text) > MAX_INPUT_CHARS:
        raise InputError(f"issue input is larger than {MAX_INPUT_CHARS} characters")
    return text


def build_request(issue: Issue, eligible_lanes: Sequence[Lane], *, include_lane_choice: bool) -> dict[str, Any]:
    """Build one gemini-decision-2 request with typed questions."""
    questions: dict[str, Any] = {
        "implementation_strategy": {
            "type": "choice",
            "instructions": (
                "Choose the implementation strategy for this box-auto issue. "
                "Use direct_edit for a small, clear single-pass change, plan_then_build "
                "when the change needs an explicit plan before edits, and "
                "needs_clarification when missing requirements block a safe start."
            ),
            "criteria": {
                "direct_edit": "A small, clear change can be implemented in one pass without a separate plan.",
                "plan_then_build": "The change benefits from a recorded plan pass before implementation.",
                "needs_clarification": "Key requirements or acceptance criteria are missing or contradictory.",
            },
        },
    }
    if include_lane_choice:
        if len(eligible_lanes) < 2:
            raise InputError("selected_lane requires at least two eligible lanes")
        questions["selected_lane"] = {
            "type": "choice",
            "instructions": (
                "Select the best eligible box execution lane for this issue. "
                "Only choose from the criteria listed here."
            ),
            "criteria": {lane.name: lane.description for lane in eligible_lanes},
        }
    questions["high_risk_change"] = {
        "type": "noul",
        "instructions": (
            "Does this issue touch locks, concurrency, control flow, authentication, "
            "secrets, or CI workflows?"
        ),
        "criteria": {
            "true_description": (
                "The change can affect locks, concurrency, control flow, auth, secrets, "
                "or CI workflows."
            ),
            "false_description": "The change is limited to ordinary local code or docs without those risks.",
        },
    }
    questions["material_ambiguity"] = {
        "type": "noul",
        "instructions": (
            "Are key requirements or acceptance criteria missing or too unclear to start safely?"
        ),
        "criteria": {
            "true_description": "A required behavior, constraint, or acceptance check is missing or contradictory.",
            "false_description": "The issue states enough requirements and acceptance criteria to proceed.",
        },
    }
    questions["complexity"] = {
        "type": "score",
        "instructions": (
            "Rate the implementation complexity of this issue from 1 to 5 using the "
            "ordered rubric levels."
        ),
        "criteria": list(COMPLEXITY_RUBRIC),
    }
    return {
        "model": MODEL,
        "input": issue_input_text(issue),
        "questions": questions,
    }


class DecisionsClient:
    """Minimal Gemini Decisions API client with an injectable transport for tests."""

    def __init__(
        self,
        api_key: str,
        *,
        endpoint: str = DEFAULT_ENDPOINT,
        timeout: float = DEFAULT_TIMEOUT,
        transport: Callable[[urllib.request.Request, float], tuple[int, bytes | str]] | None = None,
    ) -> None:
        if not api_key or not api_key.strip():
            raise UsageError("GEMINI_API_KEY is not set; nothing sent")
        if not endpoint:
            raise UsageError("Decisions API endpoint must be non-empty")
        if not math.isfinite(timeout) or timeout <= 0:
            raise UsageError("--timeout must be a positive number")
        self.api_key = api_key
        self.endpoint = endpoint
        self.timeout = timeout
        self.transport = transport or self._default_transport

    @staticmethod
    def _default_transport(request: urllib.request.Request, timeout: float) -> tuple[int, bytes]:
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                status = getattr(response, "status", None)
                if status is None:
                    status = response.getcode()
                return int(status), response.read()
        except urllib.error.HTTPError as exc:
            try:
                body = exc.read()
            except OSError:
                body = b""
            return int(exc.code), body

    def evaluate(self, payload: dict[str, Any]) -> dict[str, Any]:
        data = json.dumps(payload).encode("utf-8")
        request = urllib.request.Request(
            self.endpoint,
            data=data,
            method="POST",
            headers={
                "x-goog-api-key": self.api_key,
                "Content-Type": "application/json",
            },
        )
        try:
            status, body = self.transport(request, self.timeout)
        except BoxAutoError:
            raise
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise ApiError(f"Decisions API call failed: {exc}") from exc
        if status != 200:
            raise ApiError(f"Decisions API call failed (HTTP {status})")
        if isinstance(body, bytes):
            try:
                text = body.decode("utf-8")
            except UnicodeDecodeError as exc:
                raise ApiError("Decisions API response is not valid UTF-8") from exc
        else:
            text = body
        try:
            parsed = json.loads(text)
        except json.JSONDecodeError as exc:
            raise ApiError(f"Decisions API response is not valid JSON: {exc.msg}") from exc
        if not isinstance(parsed, dict):
            raise ApiError("Decisions API response must be a JSON object")
        return parsed


def _response_number(value: Any, path: str, *, minimum: float | None = None, maximum: float | None = None) -> float:
    try:
        return _parse_number(value, path, minimum=minimum, maximum=maximum)
    except InputError as exc:
        raise ApiError(str(exc)) from exc


def _parse_choice_answer(answer: Any, key: str, allowed: Sequence[str]) -> dict[str, Any]:
    if not isinstance(answer, dict):
        raise ApiError(
            f"Decisions API response is missing answer: {key} (got {_json_type_name(answer)})"
        )
    if answer.get("type") != "choice":
        raise ApiError(
            f"answer {key} must have type choice (got {_json_type_name(answer.get('type'))})"
        )
    choice = answer.get("choice")
    if not isinstance(choice, str) or choice not in allowed:
        raise ApiError(
            f"answer {key}.choice has an invalid choice: {choice!r} "
            f"(got {_json_type_name(choice)})"
        )
    raw_probabilities = answer.get("probabilities")
    if not isinstance(raw_probabilities, dict):
        raise ApiError(
            f"answer {key} is missing probabilities (got {_json_type_name(raw_probabilities)})"
        )
    if set(raw_probabilities) != set(allowed):
        raise ApiError(f"answer {key} probabilities must cover exactly: {', '.join(allowed)}")
    probabilities = {
        option: _response_number(raw_probabilities[option], f"answer {key}.probabilities.{option}", minimum=0.0, maximum=1.0)
        for option in allowed
    }
    confidence = _response_number(answer.get("confidence"), f"answer {key}.confidence", minimum=0.0, maximum=1.0)
    return {
        "type": "choice",
        "choice": choice,
        "probabilities": probabilities,
        "confidence": confidence,
    }


def _parse_noul_answer(answer: Any, key: str) -> dict[str, Any]:
    if not isinstance(answer, dict):
        raise ApiError(
            f"Decisions API response is missing answer: {key} (got {_json_type_name(answer)})"
        )
    if answer.get("type") != "noul":
        raise ApiError(
            f"answer {key} must have type noul (got {_json_type_name(answer.get('type'))})"
        )
    probability = _response_number(answer.get("noul"), f"answer {key}.noul", minimum=0.0, maximum=1.0)
    confidence = _response_number(answer.get("confidence"), f"answer {key}.confidence", minimum=0.0, maximum=1.0)
    return {
        "type": "noul",
        "noul": probability,
        "probability": probability,
        "confidence": confidence,
        "value": probability >= 0.5,
    }


def _parse_score_probabilities(raw: Any, key: str, levels: int) -> dict[str, float]:
    expected_keys = [str(index) for index in range(levels)]
    if isinstance(raw, list):
        if len(raw) != levels:
            raise ApiError(f"answer {key} probabilities must have {levels} levels")
        items = {str(index): value for index, value in enumerate(raw)}
    elif isinstance(raw, dict):
        if set(raw) != set(expected_keys):
            raise ApiError(f"answer {key} probabilities must cover exactly levels 0 to {levels - 1}")
        items = raw
    else:
        raise ApiError(
            f"answer {key} is missing probabilities (got {_json_type_name(raw)})"
        )
    return {
        level: _response_number(items[level], f"answer {key}.probabilities.{level}", minimum=0.0, maximum=1.0)
        for level in expected_keys
    }


def _parse_score_legend(raw: Any, key: str) -> list[str] | dict[str, str] | None:
    """Accept the optional score legend as a list of labels or an index-to-label map.

    The live Decisions API returns ``legend`` as an object keyed by the 0-based
    level index, while older fixtures and some clients use a list. Both shapes
    are preserved; other shapes fail with the field name and received JSON type.
    """
    if raw is None:
        return None
    if isinstance(raw, list):
        if all(isinstance(item, str) for item in raw):
            return list(raw)
        raise ApiError(
            f"answer {key}.legend must be a list of strings or an object of strings "
            f"(got list with non-string items)"
        )
    if isinstance(raw, dict):
        if all(isinstance(item, str) for item in raw.values()):
            return dict(raw)
        raise ApiError(
            f"answer {key}.legend must be a list of strings or an object of strings "
            f"(got dict with non-string values)"
        )
    raise ApiError(
        f"answer {key}.legend must be a list of strings or an object of strings "
        f"(got {_json_type_name(raw)})"
    )


def _parse_score_answer(answer: Any, key: str, levels: int) -> dict[str, Any]:
    if not isinstance(answer, dict):
        raise ApiError(
            f"Decisions API response is missing answer: {key} (got {_json_type_name(answer)})"
        )
    if answer.get("type") != "score":
        raise ApiError(
            f"answer {key} must have type score (got {_json_type_name(answer.get('type'))})"
        )
    score = _response_number(answer.get("score"), f"answer {key}.score", minimum=0.0, maximum=float(levels - 1))
    probabilities = _parse_score_probabilities(answer.get("probabilities"), key, levels)
    confidence = _response_number(answer.get("confidence"), f"answer {key}.confidence", minimum=0.0, maximum=1.0)
    legend = _parse_score_legend(answer.get("legend"), key)
    complexity = min(5.0, max(1.0, 1.0 + score))
    level = min(5, max(1, int(math.floor(complexity + 0.5))))
    return {
        "type": "score",
        "score": score,
        "complexity": round(complexity, 4),
        "complexity_level": level,
        "probabilities": probabilities,
        "legend": legend,
        "confidence": confidence,
    }


def _parse_usage(raw: Any) -> dict[str, int]:
    if raw is None:
        return {"total_input_tokens": 0, "total_output_tokens": 0}
    if not isinstance(raw, dict):
        raise ApiError(f"Decisions API usage must be an object (got {_json_type_name(raw)})")
    out: dict[str, int] = {}
    for key in ("total_input_tokens", "total_output_tokens"):
        value = raw.get(key, 0)
        if isinstance(value, bool) or not isinstance(value, int) or value < 0:
            raise ApiError(
                f"Decisions API usage.{key} must be a non-negative integer "
                f"(got {_json_type_name(value)})"
            )
        out[key] = value
    return out


def parse_response(
    response: Any,
    eligible_lane_names: Sequence[str],
    *,
    include_lane_choice: bool,
) -> tuple[dict[str, Any], dict[str, int]]:
    """Parse and validate one Decisions API response."""
    if not isinstance(response, dict):
        raise ApiError(
            f"Decisions API response must be a JSON object (got {_json_type_name(response)})"
        )
    answers = response.get("answers")
    if not isinstance(answers, dict):
        raise ApiError(
            f"Decisions API response is missing answers object (got {_json_type_name(answers)})"
        )
    parsed: dict[str, Any] = {
        "implementation_strategy": _parse_choice_answer(
            answers.get("implementation_strategy"), "implementation_strategy", STRATEGIES
        ),
        "selected_lane": (
            _parse_choice_answer(answers.get("selected_lane"), "selected_lane", eligible_lane_names)
            if include_lane_choice
            else None
        ),
        "high_risk_change": _parse_noul_answer(answers.get("high_risk_change"), "high_risk_change"),
        "material_ambiguity": _parse_noul_answer(answers.get("material_ambiguity"), "material_ambiguity"),
        "complexity": _parse_score_answer(answers.get("complexity"), "complexity", len(COMPLEXITY_RUBRIC)),
    }
    return parsed, _parse_usage(response.get("usage"))


def apply_policy(parsed_answers: Mapping[str, Any], gate: GateResult, threshold: float) -> dict[str, Any]:
    """Apply confidence and high-risk fallback rules to parsed model answers."""
    strategy_answer = parsed_answers["implementation_strategy"]
    lane_answer = parsed_answers["selected_lane"]
    high_answer = parsed_answers["high_risk_change"]
    ambiguity_answer = parsed_answers["material_ambiguity"]
    complexity_answer = parsed_answers["complexity"]

    reasons: list[str] = []
    actions: list[str] = []

    high_probability = high_answer["probability"]
    high_confidence = high_answer["confidence"]
    if high_probability >= 0.5:
        reasons.append("high_risk_change")
    if high_confidence < threshold:
        reasons.append("low_confidence_high_risk_change")
    high_risk_change = high_probability >= 0.5 or high_confidence < threshold

    ambiguity_probability = ambiguity_answer["probability"]
    ambiguity_confidence = ambiguity_answer["confidence"]
    if ambiguity_probability >= 0.5:
        reasons.append("material_ambiguity")
    if ambiguity_confidence < threshold:
        reasons.append("low_confidence_material_ambiguity")
    material_ambiguity = ambiguity_probability >= 0.5 or ambiguity_confidence < threshold

    strategy_confidence = strategy_answer["confidence"]
    strategy_low_confidence = strategy_confidence < threshold
    if strategy_low_confidence:
        reasons.append("low_confidence_implementation_strategy")

    lane_confidence: float | None = None
    lane_low_confidence = False
    if lane_answer is not None:
        lane_confidence = lane_answer["confidence"]
        lane_low_confidence = lane_confidence < threshold
        if lane_low_confidence:
            reasons.append("low_confidence_selected_lane")

    complexity_confidence = complexity_answer["confidence"]
    complexity_low_confidence = complexity_confidence < threshold
    if complexity_low_confidence:
        reasons.append("low_confidence_complexity")

    if gate.selected is not None:
        chooser = "machine-gate"
        chosen_lane = gate.selected.name
        lane_action = "machine_gate"
    else:
        chooser = "decision-model"
        if lane_answer is None:
            raise ApiError("selected_lane answer is required when multiple lanes are eligible")
        if high_risk_change or lane_low_confidence:
            chosen_lane = gate.strongest.name
            lane_action = "strongest_eligible_lane"
            actions.append("lane_strongest_eligible")
        else:
            chosen_lane = lane_answer["choice"]
            lane_action = "model"

    model_strategy = strategy_answer["choice"]
    if material_ambiguity:
        implementation_strategy = "needs_clarification"
        strategy_action = "needs_clarification_material_ambiguity"
        actions.append("strategy_needs_clarification")
    elif model_strategy == "needs_clarification":
        implementation_strategy = "needs_clarification"
        strategy_action = "model_needs_clarification"
    elif high_risk_change or strategy_low_confidence or complexity_low_confidence:
        implementation_strategy = "plan_then_build"
        strategy_action = "plan_then_build_conservative"
        actions.append("strategy_plan_then_build")
    else:
        implementation_strategy = model_strategy
        strategy_action = "model"

    fallback_reasons = reasons
    fallback = {
        "triggered": bool(fallback_reasons),
        "reason": fallback_reasons[0] if fallback_reasons else None,
        "reasons": list(fallback_reasons),
        "actions": actions,
        "lane_action": lane_action,
        "strategy_action": strategy_action,
    }

    confidences: dict[str, float | None] = {
        "implementation_strategy": strategy_confidence,
        "selected_lane": lane_confidence,
        "high_risk_change": high_confidence,
        "material_ambiguity": ambiguity_confidence,
        "complexity": complexity_confidence,
    }
    present_confidences = [value for value in confidences.values() if value is not None]
    confidences["min"] = min(present_confidences)

    probabilities = {
        "implementation_strategy": strategy_answer["probabilities"],
        "selected_lane": lane_answer["probabilities"] if lane_answer is not None else None,
        "high_risk_change": high_probability,
        "material_ambiguity": ambiguity_probability,
        "complexity": complexity_answer["probabilities"],
    }

    return {
        "chooser": chooser,
        "chosen_lane": chosen_lane,
        "implementation_strategy": implementation_strategy,
        "high_risk_change": high_risk_change,
        "material_ambiguity": material_ambiguity,
        "complexity": complexity_answer["complexity"],
        "complexity_level": complexity_answer["complexity_level"],
        "fallback_reason": fallback["reason"],
        "fallback": fallback,
        "probabilities": probabilities,
        "confidence": confidences,
    }


def _issue_summary(issue: Issue) -> dict[str, Any]:
    return {
        "repo": issue.repo,
        "number": issue.number,
        "title": issue.title,
        "labels": list(issue.labels),
        "url": issue.url,
        "state": issue.state,
        "comment_count": len(issue.comments),
    }


def _lane_summary(lane: Lane) -> dict[str, Any]:
    return {
        "name": lane.name,
        "strength": lane.strength,
        "description": lane.description,
    }


def _format_number(value: Any) -> str:
    if value is None:
        return "n/a"
    return f"{float(value):.4f}"


def _format_bool(value: Any) -> str:
    if value is None:
        return "pending"
    return "true" if value else "false"


def render_markdown(artifact: Mapping[str, Any]) -> str:
    """Render a concise Markdown summary for run logs."""
    issue = artifact.get("issue") or {}
    title = str(issue.get("title") or "").replace("\n", " ").strip()
    if issue.get("repo") and issue.get("number") is not None:
        issue_label = f"{issue['repo']}#{issue['number']} {title}".strip()
    elif issue.get("number") is not None:
        issue_label = f"#{issue['number']} {title}".strip()
    else:
        issue_label = title or "(unknown issue)"

    lines = ["# box-auto decision", ""]
    if artifact.get("dry_run"):
        lines.append("- Status: dry run (no Decisions API call)")
    if artifact.get("decision_complete") is False:
        lines.append("- Decision: incomplete (model questions not evaluated)")
    lines.append(f"- Issue: {issue_label}")
    lines.append(f"- Chooser: {artifact.get('chooser')}")
    lines.append(f"- Chosen lane: {artifact.get('chosen_lane') or 'pending'}")
    lines.append(f"- Implementation strategy: {artifact.get('implementation_strategy') or 'pending'}")

    confidence = artifact.get("confidence") or {}
    probabilities = artifact.get("probabilities") or {}
    model_answers = artifact.get("model_answers") or {}
    high_risk = artifact.get("high_risk_change")
    ambiguity = artifact.get("material_ambiguity")
    high_probability = probabilities.get("high_risk_change") if isinstance(probabilities, dict) else None
    ambiguity_probability = probabilities.get("material_ambiguity") if isinstance(probabilities, dict) else None

    lines.append(
        f"- High risk change: {_format_bool(high_risk)} "
        f"(p={_format_number(high_probability)}, confidence={_format_number(confidence.get('high_risk_change'))})"
    )
    lines.append(
        f"- Material ambiguity: {_format_bool(ambiguity)} "
        f"(p={_format_number(ambiguity_probability)}, confidence={_format_number(confidence.get('material_ambiguity'))})"
    )
    if artifact.get("complexity") is None:
        lines.append("- Complexity: pending")
    else:
        level = artifact.get("complexity_level")
        lines.append(
            f"- Complexity: {level}/5 (expected {artifact.get('complexity')}, "
            f"confidence={_format_number(confidence.get('complexity'))})"
        )

    fallback = artifact.get("fallback") or {}
    if artifact.get("decision_complete") is False:
        lines.append("- Fallback: not evaluated")
    elif fallback.get("triggered"):
        action_text = ", ".join(fallback.get("actions") or []) or "none"
        reason_text = ", ".join(fallback.get("reasons") or [])
        lines.append(f"- Fallback: {reason_text} (actions: {action_text})")
    else:
        lines.append("- Fallback: none")

    eligible = artifact.get("eligible_lanes") or []
    eligible_names = ", ".join(str(lane.get("name")) for lane in eligible if isinstance(lane, dict))
    lines.append(f"- Eligible lanes: {eligible_names or 'none'}")

    gate = artifact.get("gate") or {}
    excluded: list[str] = []
    for candidate in gate.get("candidates") or []:
        if not candidate.get("eligible"):
            reasons = ", ".join(candidate.get("reasons") or [])
            excluded.append(f"{candidate.get('name')} ({reasons})")
    lines.append(f"- Excluded lanes: {', '.join(excluded) if excluded else 'none'}")

    api_info = artifact.get("api") or {}
    if api_info.get("mock"):
        lines.append("- API: mocked response (no network call)")
    elif api_info.get("called"):
        usage = api_info.get("usage") or {}
        lines.append(
            f"- API: called (input tokens: {usage.get('total_input_tokens', 0)}, "
            f"output tokens: {usage.get('total_output_tokens', 0)})"
        )
    else:
        lines.append("- API: not called")
    lines.append(f"- Model: {artifact.get('model', MODEL)}, threshold {float(artifact.get('threshold', DEFAULT_THRESHOLD)):.2f}")

    if isinstance(model_answers, dict) and model_answers:
        strategy_answer = model_answers.get("implementation_strategy") or {}
        if strategy_answer:
            lines.append(
                f"- Model strategy choice: {strategy_answer.get('choice')} "
                f"(confidence={_format_number(strategy_answer.get('confidence'))})"
            )
        lane_answer = model_answers.get("selected_lane")
        if isinstance(lane_answer, dict) and lane_answer:
            lines.append(
                f"- Model lane choice: {lane_answer.get('choice')} "
                f"(confidence={_format_number(lane_answer.get('confidence'))})"
            )
    return "\n".join(lines)


def build_decision_artifact(
    issue: Issue,
    gate: GateResult,
    parsed_answers: Mapping[str, Any],
    threshold: float,
    api_info: Mapping[str, Any],
    *,
    dry_run: bool = False,
) -> dict[str, Any]:
    policy = apply_policy(parsed_answers, gate, threshold)
    artifact: dict[str, Any] = {
        "schema_version": 1,
        "issue": _issue_summary(issue),
        "model": MODEL,
        "threshold": threshold,
        "chooser": policy["chooser"],
        "chosen_lane": policy["chosen_lane"],
        "implementation_strategy": policy["implementation_strategy"],
        "high_risk_change": policy["high_risk_change"],
        "material_ambiguity": policy["material_ambiguity"],
        "complexity": policy["complexity"],
        "complexity_level": policy["complexity_level"],
        "fallback_reason": policy["fallback_reason"],
        "fallback": policy["fallback"],
        "eligible_lanes": [_lane_summary(lane) for lane in gate.eligible],
        "gate": gate.to_dict(),
        "model_answers": dict(parsed_answers),
        "probabilities": policy["probabilities"],
        "confidence": policy["confidence"],
        "api": dict(api_info),
        "dry_run": dry_run,
        "decision_complete": True,
    }
    artifact["summary_markdown"] = render_markdown(artifact)
    return artifact


def build_dry_run_artifact(
    issue: Issue,
    gate: GateResult,
    request: Mapping[str, Any],
    threshold: float,
    *,
    endpoint: str | None,
) -> dict[str, Any]:
    chooser = "machine-gate" if gate.selected is not None else "decision-model"
    artifact: dict[str, Any] = {
        "schema_version": 1,
        "issue": _issue_summary(issue),
        "model": MODEL,
        "threshold": threshold,
        "chooser": chooser,
        "chosen_lane": gate.selected.name if gate.selected is not None else None,
        "implementation_strategy": None,
        "high_risk_change": None,
        "material_ambiguity": None,
        "complexity": None,
        "complexity_level": None,
        "fallback_reason": None,
        "fallback": {
            "triggered": False,
            "reason": None,
            "reasons": [],
            "actions": [],
            "lane_action": "machine_gate" if gate.selected is not None else "pending",
            "strategy_action": "pending",
        },
        "eligible_lanes": [_lane_summary(lane) for lane in gate.eligible],
        "gate": gate.to_dict(),
        "request": dict(request),
        "model_answers": None,
        "probabilities": None,
        "confidence": None,
        "api": {
            "called": False,
            "mock": False,
            "endpoint": endpoint,
            "usage": None,
        },
        "dry_run": True,
        "decision_complete": False,
    }
    artifact["summary_markdown"] = render_markdown(artifact)
    return artifact


def _parse_threshold(value: str) -> float:
    try:
        parsed = float(value)
    except ValueError as exc:
        raise UsageError("--threshold must be a number between 0 and 1") from exc
    if not math.isfinite(parsed) or parsed < 0.0 or parsed > 1.0:
        raise UsageError("--threshold must be a number between 0 and 1")
    return parsed


def _parse_timeout(value: str) -> float:
    try:
        parsed = float(value)
    except ValueError as exc:
        raise UsageError("--timeout must be a positive number") from exc
    if not math.isfinite(parsed) or parsed <= 0:
        raise UsageError("--timeout must be a positive number")
    return parsed


def _parse_positive_int(value: str, flag: str) -> int:
    if not re.fullmatch(r"[0-9]+", value) or int(value) <= 0:
        raise UsageError(f"{flag} must be a positive integer (got {value})")
    return int(value)


def _build_parser() -> argparse.ArgumentParser:
    class Parser(argparse.ArgumentParser):
        def error(self, message: str) -> None:
            raise UsageError(message)

    parser = Parser(
        prog="box-auto",
        description=(
            "Route a box-auto issue with a deterministic hard-constraint gate and one "
            "gemini-decision-2 Decisions API request. Read-only against GitHub."
        ),
        epilog=(
            "Exit codes: 0 decided or dry run printed, 1 API/fetch/parse failure, "
            "2 usage, input, configuration, or no-eligible-lane refusal."
        ),
    )
    parser.add_argument("--issue-file", "--input", "--issue-json", dest="issue_file", help="Issue JSON file")
    parser.add_argument("--repo", help="Repository in owner/repo form; used with --issue or as issue metadata")
    parser.add_argument("--issue", help="Issue number to read with read-only gh issue view")
    parser.add_argument(
        "--lanes-file",
        help="Lane catalog JSON file (or set BOX_AUTO_LANES_FILE; flag takes precedence)",
    )
    parser.add_argument(
        "--validate-catalog",
        metavar="PATH",
        help="Validate a lane catalog offline and exit; issue inputs and routing options are ignored",
    )
    parser.add_argument(
        "--availability",
        action="append",
        default=[],
        metavar="LANE=STATE",
        help="Override lane availability: available, exhausted, or unavailable (repeatable)",
    )
    parser.add_argument(
        "--quota",
        action="append",
        default=[],
        metavar="LANE=NUMBER",
        help="Override remaining quota for a lane; zero or less marks it exhausted (repeatable)",
    )
    parser.add_argument("--force-lane", help="Hard rule: select this lane if it is eligible")
    parser.add_argument("--now", help="ISO-8601 clock override for peak windows and lane expiry")
    parser.add_argument("--timezone", help="IANA timezone override for peak windows and lane expiry")
    parser.add_argument(
        "--surface",
        choices=SURFACES,
        default="box",
        help="Execution surface for lane filtering (default: box)",
    )
    parser.add_argument(
        "--threshold",
        default=str(DEFAULT_THRESHOLD),
        help=f"Confidence threshold from 0 to 1 (default: {DEFAULT_THRESHOLD:.2f})",
    )
    parser.add_argument(
        "--endpoint",
        help=f"Decisions API endpoint (default: {DEFAULT_ENDPOINT}; env: BOX_AUTO_DECISIONS_ENDPOINT)",
    )
    parser.add_argument("--timeout", default=str(DEFAULT_TIMEOUT), help="Decisions API timeout in seconds")
    parser.add_argument(
        "--mock-response",
        "--mock",
        dest="mock_response",
        help="Read a mocked Decisions API response JSON file instead of calling the network",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print the gate result and planned request without calling the network",
    )
    parser.add_argument(
        "--format",
        choices=("json", "markdown", "both"),
        default="json",
        help="Stdout format (default: json; both prints JSON then Markdown)",
    )
    parser.add_argument("--json-out", help="Write the JSON decision artifact to this path")
    parser.add_argument("--markdown-out", help="Write the Markdown summary to this path")
    parser.add_argument(
        "--require-label",
        action="append",
        default=[],
        metavar="LABEL",
        help="Fail closed unless the issue carries this label (repeatable)",
    )
    return parser


def _write_text(path_text: str, text: str) -> None:
    path = Path(path_text)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
    except OSError as exc:
        raise BoxAutoError(f"cannot write output file {path}: {exc}") from exc


def main(
    argv: Sequence[str] | None = None,
    *,
    env: Mapping[str, str] | None = None,
    transport: Callable[[urllib.request.Request, float], tuple[int, bytes | str]] | None = None,
    stdout: Any = None,
    stderr: Any = None,
) -> int:
    """CLI entry point. Returns an exit code instead of calling sys.exit."""
    effective_env = dict(os.environ) if env is None else dict(env)
    out_stream = stdout if stdout is not None else sys.stdout
    err_stream = stderr if stderr is not None else sys.stderr
    secret = effective_env.get("GEMINI_API_KEY", "")
    parser = _build_parser()
    try:
        args = parser.parse_args(argv)
        if args.validate_catalog is not None:
            catalog = load_lane_catalog(args.validate_catalog)
            out_stream.write(
                f"box-auto: catalog valid: {args.validate_catalog} "
                f"({len(catalog.lanes)} lanes)\n"
            )
            return 0
        lanes_file = (
            args.lanes_file
            if args.lanes_file is not None
            else effective_env.get("BOX_AUTO_LANES_FILE")
        )
        if not lanes_file:
            raise UsageError(
                "lane catalog is required; provide --lanes-file <path> or set "
                "BOX_AUTO_LANES_FILE; see --help"
            )
        threshold = _parse_threshold(args.threshold)
        timeout = _parse_timeout(args.timeout)
        endpoint = args.endpoint or effective_env.get("BOX_AUTO_DECISIONS_ENDPOINT") or DEFAULT_ENDPOINT

        if args.repo is not None and not REPO_RE.fullmatch(args.repo):
            raise UsageError("--repo must be owner/repo")
        if args.issue is not None and args.repo is None:
            raise UsageError("--issue requires --repo")
        if args.issue is not None and args.issue_file is not None:
            raise UsageError("use either --issue-file or --repo with --issue, not both")
        if args.issue_file is None and args.issue is None:
            raise UsageError("provide --issue-file, or --repo with --issue")
        if args.issue_file is None and args.repo is None:
            raise UsageError("--issue requires --repo")
        issue_number = _parse_positive_int(args.issue, "--issue") if args.issue is not None else None

        offline = bool(args.dry_run or args.mock_response)
        if not offline and not secret.strip():
            raise UsageError(
                "GEMINI_API_KEY is not set; nothing sent "
                "(use --dry-run or --mock-response for offline runs)"
            )

        catalog = load_lane_catalog(lanes_file, timezone_override=args.timezone)
        catalog = apply_lane_overrides(catalog, args.availability, args.quota)
        now = parse_now(args.now, catalog.timezone)
        gate = evaluate_gate(catalog, now, forced_lane=args.force_lane, surface=args.surface)

        if args.issue_file is not None:
            issue_data = _load_json_file(Path(args.issue_file), "issue file", error_cls=InputError)
            issue = parse_issue(issue_data, repo=args.repo)
        else:
            if issue_number is None:
                raise UsageError("--issue requires --repo")
            issue = fetch_issue(args.repo or "", issue_number, env=effective_env)

        for required_label in args.require_label:
            if required_label not in issue.labels:
                raise InputError(f"issue is missing required label: {required_label}")

        include_lane_choice = gate.selected is None
        request = build_request(issue, gate.eligible, include_lane_choice=include_lane_choice)

        if args.mock_response:
            response_data = _load_json_file(
                Path(args.mock_response), "mock response file", error_cls=ApiError
            )
            parsed_answers, usage = parse_response(
                response_data,
                [lane.name for lane in gate.eligible],
                include_lane_choice=include_lane_choice,
            )
            api_info = {"called": False, "mock": True, "endpoint": None, "usage": usage}
            artifact = build_decision_artifact(
                issue,
                gate,
                parsed_answers,
                threshold,
                api_info,
                dry_run=bool(args.dry_run),
            )
        elif args.dry_run:
            artifact = build_dry_run_artifact(
                issue,
                gate,
                request,
                threshold,
                endpoint=endpoint,
            )
        else:
            client = DecisionsClient(
                secret,
                endpoint=endpoint,
                timeout=timeout,
                transport=transport,
            )
            response_data = client.evaluate(request)
            parsed_answers, usage = parse_response(
                response_data,
                [lane.name for lane in gate.eligible],
                include_lane_choice=include_lane_choice,
            )
            api_info = {
                "called": True,
                "mock": False,
                "endpoint": endpoint,
                "usage": usage,
            }
            artifact = build_decision_artifact(
                issue,
                gate,
                parsed_answers,
                threshold,
                api_info,
                dry_run=False,
            )

        json_text = json.dumps(artifact, indent=2, ensure_ascii=False) + "\n"
        markdown_text = str(artifact["summary_markdown"]).rstrip("\n") + "\n"
        if args.json_out:
            _write_text(args.json_out, json_text)
        if args.markdown_out:
            _write_text(args.markdown_out, markdown_text)

        if args.format == "json":
            out_stream.write(json_text)
        elif args.format == "markdown":
            out_stream.write(markdown_text)
        else:
            out_stream.write(json_text + "\n" + markdown_text)
        return 0
    except BoxAutoError as exc:
        message = str(exc)
        if secret:
            message = message.replace(secret, "[redacted]")
        err_stream.write(f"box-auto: {message}\n")
        return exc.exit_code


if __name__ == "__main__":
    sys.exit(main())
