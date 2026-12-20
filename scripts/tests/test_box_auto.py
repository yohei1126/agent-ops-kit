#!/usr/bin/env python3
"""Unit tests for scripts/box_auto.py with mocked Decisions API responses.

Run: python3 -m unittest scripts/tests/test_box_auto.py
No test makes a live API or GitHub call.
"""
from __future__ import annotations

import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
import urllib.error
import urllib.request
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(SCRIPTS))

import box_auto

STRATEGIES = ["direct_edit", "plan_then_build", "needs_clarification"]


def base_env(**overrides: str) -> dict[str, str]:
    env = dict(os.environ)
    env.pop("GEMINI_API_KEY", None)
    env.pop("BOX_AUTO_DECISIONS_ENDPOINT", None)
    env.update(overrides)
    return env


def choice_answer(choice: str, allowed: list[str], confidence: float = 0.9) -> dict:
    if len(allowed) == 1:
        probabilities = {allowed[0]: 1.0}
    else:
        other = (1.0 - 0.85) / (len(allowed) - 1)
        probabilities = {
            option: (0.85 if option == choice else round(other, 6)) for option in allowed
        }
    return {
        "type": "choice",
        "choice": choice,
        "probabilities": probabilities,
        "confidence": confidence,
    }


def make_response(
    *,
    strategy: str = "direct_edit",
    strategy_conf: float = 0.9,
    lanes: list[str] | None = None,
    lane: str = "opencode",
    lane_conf: float = 0.9,
    high: float = 0.05,
    high_conf: float = 0.9,
    ambiguous: float = 0.05,
    ambiguity_conf: float = 0.9,
    complexity: float = 2.0,
    complexity_conf: float = 0.9,
) -> dict:
    answers = {
        "implementation_strategy": choice_answer(strategy, STRATEGIES, strategy_conf),
        "high_risk_change": {"type": "noul", "noul": high, "confidence": high_conf},
        "material_ambiguity": {"type": "noul", "noul": ambiguous, "confidence": ambiguity_conf},
        "complexity": {
            "type": "score",
            "score": complexity,
            "probabilities": {str(index): 0.2 for index in range(5)},
            "confidence": complexity_conf,
        },
    }
    if lanes is not None:
        answers["selected_lane"] = choice_answer(lane, lanes, lane_conf)
    return {
        "answers": answers,
        "usage": {"total_input_tokens": 1234, "total_output_tokens": 0},
    }


class BoxAutoTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="test-box-auto.")
        self.tmp = Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)

    def write_json(self, name: str, data: object) -> Path:
        path = self.tmp / name
        path.write_text(json.dumps(data), encoding="utf-8")
        return path

    def issue_file(self, **overrides: object) -> Path:
        data = {
            "title": "box-auto: route one issue",
            "body": "## Why\nNeed routing.\n## Done when\n- tests pass",
            "number": 290,
            "labels": [{"name": "box-auto"}],
            "comments": [
                {"body": "Keep GitHub read-only.", "author": {"login": "operator"}}
            ],
            "repo_metadata": {"visibility": "public", "default_branch": "main"},
        }
        data.update(overrides)
        return self.write_json("issue.json", data)

    def lanes_file(self, lanes: list[dict], **top: object) -> Path:
        data: dict[str, object] = {"lanes": lanes}
        data.update(top)
        return self.write_json("lanes.json", data)

    def mock_response_file(self, response: object) -> Path:
        return self.write_json("response.json", response)

    def default_lanes(self) -> list[dict]:
        return [
            {
                "name": "opencode",
                "strength": 30,
                "description": "Local OpenCode lane.",
            },
            {
                "name": "goat",
                "strength": 20,
                "description": "Box Command Code lane.",
            },
        ]

    def run_main(
        self,
        args: list[str],
        *,
        env: dict[str, str] | None = None,
        transport=None,
    ) -> tuple[int, str, str]:
        out = io.StringIO()
        err = io.StringIO()
        code = box_auto.main(
            args,
            env=env if env is not None else base_env(),
            transport=transport,
            stdout=out,
            stderr=err,
        )
        return code, out.getvalue(), err.getvalue()

    def capture_transport(
        self,
        response: object | None = None,
        *,
        status: int = 200,
        body: bytes | str | None = None,
        calls: list | None = None,
        error: Exception | None = None,
    ):
        def transport(request, timeout):
            if calls is not None:
                calls.append(request)
            if error is not None:
                raise error
            if body is not None:
                return status, body
            return status, json.dumps(response).encode("utf-8")

        return transport


class MachineGateTests(BoxAutoTestCase):
    def test_peak_restricted_lane_is_excluded_during_peak(self) -> None:
        lanes = self.lanes_file(
            [
                {
                    "name": "alpha",
                    "strength": 30,
                    "peak_restricted": True,
                    "peak_windows": [{"start": "09:00", "end": "17:00"}],
                },
                {"name": "beta", "strength": 20},
            ]
        )
        issue = self.issue_file()
        calls: list = []
        response = make_response(strategy="direct_edit", strategy_conf=0.9)
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--now",
                "2026-12-20T12:00:00Z",
                "--timezone",
                "UTC",
            ],
            env=base_env(GEMINI_API_KEY="test-key"),
            transport=self.capture_transport(response, calls=calls),
        )
        self.assertEqual(code, 0, err)
        artifact = json.loads(out)
        self.assertEqual(artifact["chooser"], "machine-gate")
        self.assertEqual(artifact["chosen_lane"], "beta")
        self.assertEqual(artifact["gate"]["selected_lane"], "beta")
        self.assertTrue(artifact["gate"]["lane_choice_skipped"])
        self.assertEqual(artifact["gate"]["reason"], "only one eligible lane")
        alpha = next(c for c in artifact["gate"]["candidates"] if c["name"] == "alpha")
        self.assertFalse(alpha["eligible"])
        self.assertIn("peak_restricted", alpha["reasons"])
        self.assertEqual(len(calls), 1)
        request = json.loads(calls[0].data.decode("utf-8"))
        self.assertNotIn("selected_lane", request["questions"])
        self.assertEqual(
            set(request["questions"]),
            {
                "implementation_strategy",
                "high_risk_change",
                "material_ambiguity",
                "complexity",
            },
        )

    def test_peak_restricted_lane_is_eligible_off_peak(self) -> None:
        lanes = self.lanes_file(
            [
                {
                    "name": "alpha",
                    "strength": 30,
                    "peak_restricted": True,
                    "peak_windows": [{"start": "09:00", "end": "17:00"}],
                },
                {"name": "beta", "strength": 20},
            ]
        )
        issue = self.issue_file()
        response = make_response(lanes=["alpha", "beta"], lane="beta")
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--now",
                "2026-12-20T20:00:00Z",
            ],
            env=base_env(GEMINI_API_KEY="test-key"),
            transport=self.capture_transport(response),
        )
        self.assertEqual(code, 0, err)
        artifact = json.loads(out)
        self.assertEqual(artifact["chooser"], "decision-model")
        self.assertEqual(artifact["chosen_lane"], "beta")
        self.assertEqual(artifact["gate"]["eligible_lanes"], ["alpha", "beta"])
        self.assertFalse(artifact["gate"]["lane_choice_skipped"])

    def test_exhausted_unavailable_and_zero_quota_lanes_are_excluded(self) -> None:
        lanes = self.lanes_file(
            [
                {"name": "alpha", "strength": 30, "exhausted": True},
                {"name": "beta", "strength": 20, "available": False},
                {"name": "gamma", "strength": 10, "quota_remaining": 0},
                {"name": "delta", "strength": 5},
            ]
        )
        issue = self.issue_file()
        response = make_response()
        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes)],
            env=base_env(GEMINI_API_KEY="test-key"),
            transport=self.capture_transport(response),
        )
        self.assertEqual(code, 0, err)
        artifact = json.loads(out)
        self.assertEqual(artifact["chosen_lane"], "delta")
        self.assertEqual(artifact["chooser"], "machine-gate")
        reasons = {
            c["name"]: c["reasons"] for c in artifact["gate"]["candidates"]
        }
        self.assertIn("exhausted", reasons["alpha"])
        self.assertIn("unavailable", reasons["beta"])
        self.assertIn("quota_exhausted", reasons["gamma"])
        self.assertEqual(reasons["delta"], [])

    def test_cli_availability_and_quota_overrides_filter_lanes(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        response = make_response()
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--availability",
                "opencode=exhausted",
                "--quota",
                "goat=0",
            ],
            env=base_env(GEMINI_API_KEY="test-key"),
            transport=self.capture_transport(response),
        )
        self.assertEqual(code, 2)
        self.assertIn("no eligible box lane", err)

    def test_cli_availability_override_leaves_one_lane(self) -> None:
        lanes = self.lanes_file(
            [
                {"name": "opencode", "strength": 30},
                {"name": "goat", "strength": 20},
                {"name": "fireworks", "strength": 10},
            ]
        )
        issue = self.issue_file()
        response = make_response()
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--availability",
                "opencode=unavailable",
                "--quota",
                "goat=0",
            ],
            env=base_env(GEMINI_API_KEY="test-key"),
            transport=self.capture_transport(response),
        )
        self.assertEqual(code, 0, err)
        artifact = json.loads(out)
        self.assertEqual(artifact["chosen_lane"], "fireworks")
        self.assertEqual(artifact["chooser"], "machine-gate")

    def test_force_lane_is_machine_gate_and_skips_lane_question(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        calls: list = []
        response = make_response()
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--force-lane",
                "goat",
            ],
            env=base_env(GEMINI_API_KEY="test-key"),
            transport=self.capture_transport(response, calls=calls),
        )
        self.assertEqual(code, 0, err)
        artifact = json.loads(out)
        self.assertEqual(artifact["chooser"], "machine-gate")
        self.assertEqual(artifact["chosen_lane"], "goat")
        self.assertEqual(artifact["gate"]["reason"], "forced lane goat")
        request = json.loads(calls[0].data.decode("utf-8"))
        self.assertNotIn("selected_lane", request["questions"])

    def test_force_lane_cannot_bypass_hard_constraints(self) -> None:
        lanes = self.lanes_file(
            [
                {
                    "name": "alpha",
                    "strength": 30,
                    "peak_restricted": True,
                    "peak_windows": [{"start": "09:00", "end": "17:00"}],
                },
                {"name": "beta", "strength": 20},
            ]
        )
        issue = self.issue_file()
        calls: list = []
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--now",
                "2026-12-20T12:00:00Z",
                "--force-lane",
                "alpha",
            ],
            env=base_env(GEMINI_API_KEY="test-key"),
            transport=self.capture_transport(make_response(), calls=calls),
        )
        self.assertEqual(code, 2)
        self.assertIn("not eligible", err)
        self.assertIn("peak_restricted", err)
        self.assertEqual(calls, [])

    def test_no_eligible_lane_fails_closed_without_fabricating(self) -> None:
        lanes = self.lanes_file(
            [
                {"name": "opencode", "strength": 30, "exhausted": True},
                {"name": "goat", "strength": 20, "available": False},
            ]
        )
        issue = self.issue_file()
        calls: list = []
        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes)],
            env=base_env(GEMINI_API_KEY="test-key"),
            transport=self.capture_transport(make_response(), calls=calls),
        )
        self.assertEqual(code, 2)
        self.assertEqual(out, "")
        self.assertIn("no eligible box lane", err)
        self.assertIn("opencode", err)
        self.assertEqual(calls, [])

    def test_unknown_force_lane_is_usage_error(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes), "--force-lane", "nope"],
            env=base_env(GEMINI_API_KEY="test-key"),
        )
        self.assertEqual(code, 2)
        self.assertEqual(out, "")
        self.assertIn("unknown lane", err)


class RequestAndResponseTests(BoxAutoTestCase):
    def test_single_request_contains_all_typed_questions_and_issue_context(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file(
            title="box-auto: select strategy",
            body="Implement the routing script with unit tests.",
            comments=[{"body": "Do not modify workflows.", "author": "operator"}],
        )
        calls: list = []
        response = make_response(
            strategy="plan_then_build",
            strategy_conf=0.88,
            lanes=["opencode", "goat"],
            lane="opencode",
            lane_conf=0.91,
            high=0.1,
            high_conf=0.85,
            ambiguous=0.2,
            ambiguity_conf=0.82,
            complexity=2.5,
            complexity_conf=0.8,
        )
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--endpoint",
                "https://example.test/v1beta/decisions",
            ],
            env=base_env(GEMINI_API_KEY="secret-test-key"),
            transport=self.capture_transport(response, calls=calls),
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(len(calls), 1)
        request = calls[0]
        self.assertEqual(request.get_method(), "POST")
        self.assertEqual(request.full_url, "https://example.test/v1beta/decisions")
        headers = {key.lower(): value for key, value in request.header_items()}
        self.assertEqual(headers["x-goog-api-key"], "secret-test-key")
        self.assertEqual(headers["content-type"], "application/json")
        payload = json.loads(request.data.decode("utf-8"))
        self.assertEqual(payload["model"], "gemini-decision-2")
        self.assertIn("Title: box-auto: select strategy", payload["input"])
        self.assertIn("Implement the routing script with unit tests.", payload["input"])
        self.assertIn("Do not modify workflows.", payload["input"])
        self.assertIn("Repository metadata:", payload["input"])
        self.assertIn('"visibility": "public"', payload["input"])
        questions = payload["questions"]
        self.assertEqual(
            set(questions),
            {
                "implementation_strategy",
                "selected_lane",
                "high_risk_change",
                "material_ambiguity",
                "complexity",
            },
        )
        self.assertEqual(questions["implementation_strategy"]["type"], "choice")
        self.assertEqual(
            set(questions["implementation_strategy"]["criteria"]),
            {"direct_edit", "plan_then_build", "needs_clarification"},
        )
        self.assertEqual(questions["selected_lane"]["type"], "choice")
        self.assertEqual(
            set(questions["selected_lane"]["criteria"]), {"opencode", "goat"}
        )
        self.assertEqual(questions["high_risk_change"]["type"], "noul")
        self.assertEqual(questions["material_ambiguity"]["type"], "noul")
        self.assertEqual(questions["complexity"]["type"], "score")
        self.assertEqual(len(questions["complexity"]["criteria"]), 5)

        artifact = json.loads(out)
        self.assertEqual(artifact["model"], "gemini-decision-2")
        self.assertEqual(artifact["chosen_lane"], "opencode")
        self.assertEqual(artifact["implementation_strategy"], "plan_then_build")
        self.assertFalse(artifact["high_risk_change"])
        self.assertFalse(artifact["material_ambiguity"])
        self.assertEqual(artifact["complexity"], 3.5)
        self.assertEqual(artifact["complexity_level"], 4)
        self.assertEqual(artifact["confidence"]["implementation_strategy"], 0.88)
        self.assertEqual(artifact["confidence"]["selected_lane"], 0.91)
        self.assertEqual(artifact["probabilities"]["high_risk_change"], 0.1)
        self.assertIn("opencode", artifact["probabilities"]["selected_lane"])
        self.assertEqual(artifact["api"]["called"], True)
        self.assertEqual(artifact["api"]["usage"]["total_input_tokens"], 1234)
        self.assertNotIn("secret-test-key", out)
        self.assertNotIn("secret-test-key", err)

    def test_endpoint_environment_variable_is_used_without_flag(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        calls: list = []
        response = make_response(lanes=["opencode", "goat"], lane="opencode")
        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes)],
            env=base_env(
                GEMINI_API_KEY="test-key",
                BOX_AUTO_DECISIONS_ENDPOINT="https://env.example.test/v1beta/decisions",
            ),
            transport=self.capture_transport(response, calls=calls),
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(calls[0].full_url, "https://env.example.test/v1beta/decisions")

    def test_mock_response_mode_makes_no_network_call_and_needs_no_key(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        response = self.mock_response_file(
            make_response(
                strategy="direct_edit",
                lanes=["opencode", "goat"],
                lane="goat",
                lane_conf=0.92,
                complexity=1.0,
            )
        )
        calls: list = []
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--mock-response",
                str(response),
            ],
            env=base_env(),
            transport=self.capture_transport(make_response(), calls=calls),
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(calls, [])
        artifact = json.loads(out)
        self.assertTrue(artifact["api"]["mock"])
        self.assertFalse(artifact["api"]["called"])
        self.assertEqual(artifact["chosen_lane"], "goat")
        self.assertEqual(artifact["implementation_strategy"], "direct_edit")
        self.assertEqual(artifact["complexity"], 2.0)
        self.assertEqual(artifact["complexity_level"], 2)

    def test_score_probabilities_accept_list_form(self) -> None:
        response = make_response(lanes=["opencode", "goat"], lane="opencode")
        response["answers"]["complexity"]["probabilities"] = [0.1, 0.2, 0.4, 0.2, 0.1]
        parsed, _ = box_auto.parse_response(
            response, ["opencode", "goat"], include_lane_choice=True
        )
        self.assertEqual(parsed["complexity"]["probabilities"]["2"], 0.4)

    def test_score_legend_accepts_list_form(self) -> None:
        response = make_response(lanes=["opencode", "goat"], lane="opencode")
        legend = [
            "Trivial: a one-line change.",
            "Simple: one file with clear steps.",
            "Moderate: a few files plus tests.",
            "Large: cross-cutting changes.",
            "Risky: touches locks, auth, or CI.",
        ]
        response["answers"]["complexity"]["legend"] = list(legend)
        parsed, _ = box_auto.parse_response(
            response, ["opencode", "goat"], include_lane_choice=True
        )
        self.assertEqual(parsed["complexity"]["legend"], legend)
        self.assertEqual(parsed["complexity"]["score"], 2.0)

    def test_score_legend_accepts_object_form(self) -> None:
        # The live Decisions API on gemini-decision-2 returns legend as an
        # object keyed by the 0-based level index, not a list.
        response = make_response(lanes=["opencode", "goat"], lane="opencode")
        legend = {
            "0": "Trivial: a one-line change.",
            "1": "Simple: one file with clear steps.",
            "2": "Moderate: a few files plus tests.",
        }
        response["answers"]["complexity"]["legend"] = dict(legend)
        parsed, _ = box_auto.parse_response(
            response, ["opencode", "goat"], include_lane_choice=True
        )
        self.assertEqual(parsed["complexity"]["legend"], legend)
        self.assertEqual(parsed["complexity"]["score"], 2.0)

    def test_score_legend_defaults_to_none_when_absent(self) -> None:
        response = make_response(lanes=["opencode", "goat"], lane="opencode")
        parsed, _ = box_auto.parse_response(
            response, ["opencode", "goat"], include_lane_choice=True
        )
        self.assertIsNone(parsed["complexity"]["legend"])

    def test_score_legend_rejects_unexpected_shapes_with_type_diagnostics(self) -> None:
        valid = make_response(lanes=["opencode", "goat"], lane="opencode")
        cases = [
            ("number", 3),
            ("string", "0: trivial"),
            ("boolean", True),
            ("list with non-string items", ["trivial", 2]),
            ("dict with non-string values", {"0": "trivial", "1": 2}),
        ]
        for label, legend in cases:
            with self.subTest(label=label):
                response = json.loads(json.dumps(valid))
                response["answers"]["complexity"]["legend"] = legend
                with self.assertRaises(box_auto.ApiError) as ctx:
                    box_auto.parse_response(
                        response, ["opencode", "goat"], include_lane_choice=True
                    )
                message = str(ctx.exception)
                self.assertIn("complexity.legend", message)
                self.assertIn("got ", message)

    def test_parse_error_diagnostics_do_not_leak_the_api_key(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        response = make_response(lanes=["opencode", "goat"], lane="opencode")
        response["answers"]["complexity"]["legend"] = 42
        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes)],
            env=base_env(GEMINI_API_KEY="test-secret-key-value"),
            transport=self.capture_transport(response),
        )
        self.assertEqual(code, 1)
        self.assertIn("complexity.legend", err)
        self.assertIn("got number", err)
        self.assertNotIn("test-secret-key-value", err)

    def test_other_answer_type_mismatches_report_json_types(self) -> None:
        valid = make_response(lanes=["opencode", "goat"], lane="opencode")
        cases = [
            (
                "missing answer",
                lambda response: response["answers"].pop("high_risk_change"),
            ),
            (
                "wrong answer type",
                lambda response: response["answers"]["implementation_strategy"].update(
                    {"type": "noul"}
                ),
            ),
            (
                "wrong probability shape",
                lambda response: response["answers"]["selected_lane"].update(
                    {"probabilities": ["opencode", "goat"]}
                ),
            ),
        ]
        for label, mutate in cases:
            with self.subTest(label=label):
                response = json.loads(json.dumps(valid))
                mutate(response)
                with self.assertRaises(box_auto.ApiError) as ctx:
                    box_auto.parse_response(
                        response, ["opencode", "goat"], include_lane_choice=True
                    )
                self.assertIn("got ", str(ctx.exception))

    def test_response_parsing_rejects_malformed_payloads(self) -> None:
        valid = make_response(lanes=["opencode", "goat"], lane="opencode")
        parsed, _ = box_auto.parse_response(
            valid, ["opencode", "goat"], include_lane_choice=True
        )
        self.assertEqual(parsed["selected_lane"]["choice"], "opencode")

        cases = []
        missing = json.loads(json.dumps(valid))
        del missing["answers"]["high_risk_change"]
        cases.append(("missing answer", missing))

        wrong_type = json.loads(json.dumps(valid))
        wrong_type["answers"]["implementation_strategy"]["type"] = "noul"
        cases.append(("wrong type", wrong_type))

        bad_choice = json.loads(json.dumps(valid))
        bad_choice["answers"]["selected_lane"]["choice"] = "not-a-lane"
        cases.append(("invalid choice", bad_choice))

        bad_confidence = json.loads(json.dumps(valid))
        bad_confidence["answers"]["high_risk_change"]["confidence"] = 1.5
        cases.append(("out of range confidence", bad_confidence))

        missing_probs = json.loads(json.dumps(valid))
        del missing_probs["answers"]["implementation_strategy"]["probabilities"]
        cases.append(("missing probabilities", missing_probs))

        wrong_prob_keys = json.loads(json.dumps(valid))
        wrong_prob_keys["answers"]["selected_lane"]["probabilities"] = {"opencode": 1.0}
        cases.append(("wrong probability keys", wrong_prob_keys))

        bad_score = json.loads(json.dumps(valid))
        bad_score["answers"]["complexity"]["score"] = 5.0
        cases.append(("score out of range", bad_score))

        bad_usage = json.loads(json.dumps(valid))
        bad_usage["usage"]["total_input_tokens"] = -1
        cases.append(("negative usage", bad_usage))

        for label, payload in cases:
            with self.subTest(label=label):
                with self.assertRaises(box_auto.ApiError):
                    box_auto.parse_response(
                        payload, ["opencode", "goat"], include_lane_choice=True
                    )

    def test_single_lane_response_does_not_require_selected_lane(self) -> None:
        response = make_response()
        parsed, _ = box_auto.parse_response(
            response, ["opencode"], include_lane_choice=False
        )
        self.assertIsNone(parsed["selected_lane"])


class FallbackTests(BoxAutoTestCase):
    def run_mock(
        self,
        response: dict,
        *,
        lanes: list[dict] | None = None,
        extra_args: list[str] | None = None,
    ) -> tuple[int, dict, str]:
        lanes_path = self.lanes_file(lanes if lanes is not None else self.default_lanes())
        issue = self.issue_file()
        mock_path = self.mock_response_file(response)
        args = [
            "--issue-file",
            str(issue),
            "--lanes-file",
            str(lanes_path),
            "--mock-response",
            str(mock_path),
        ]
        if extra_args:
            args.extend(extra_args)
        code, out, err = self.run_main(args, env=base_env())
        artifact = json.loads(out) if out.strip() else {}
        return code, artifact, err

    def test_confident_safe_answers_keep_model_choices(self) -> None:
        code, artifact, err = self.run_mock(
            make_response(
                strategy="direct_edit",
                strategy_conf=0.95,
                lanes=["opencode", "goat"],
                lane="goat",
                lane_conf=0.9,
                high=0.05,
                high_conf=0.95,
                ambiguous=0.05,
                ambiguity_conf=0.95,
                complexity=1.0,
                complexity_conf=0.95,
            )
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(artifact["chooser"], "decision-model")
        self.assertEqual(artifact["chosen_lane"], "goat")
        self.assertEqual(artifact["implementation_strategy"], "direct_edit")
        self.assertFalse(artifact["fallback"]["triggered"])
        self.assertIsNone(artifact["fallback_reason"])

    def test_low_confidence_strategy_falls_back_to_plan_then_build(self) -> None:
        code, artifact, err = self.run_mock(
            make_response(
                strategy="direct_edit",
                strategy_conf=0.55,
                lanes=["opencode", "goat"],
                lane="goat",
                lane_conf=0.9,
            )
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(artifact["implementation_strategy"], "plan_then_build")
        self.assertEqual(artifact["chosen_lane"], "goat")
        self.assertIn("low_confidence_implementation_strategy", artifact["fallback"]["reasons"])
        self.assertIn("strategy_plan_then_build", artifact["fallback"]["actions"])

    def test_low_confidence_lane_falls_back_to_strongest_eligible(self) -> None:
        code, artifact, err = self.run_mock(
            make_response(
                strategy="direct_edit",
                lanes=["opencode", "goat"],
                lane="goat",
                lane_conf=0.6,
            )
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(artifact["chosen_lane"], "opencode")
        self.assertEqual(artifact["chooser"], "decision-model")
        self.assertIn("low_confidence_selected_lane", artifact["fallback"]["reasons"])
        self.assertIn("lane_strongest_eligible", artifact["fallback"]["actions"])

    def test_high_risk_falls_back_to_plan_then_build_and_strongest_lane(self) -> None:
        code, artifact, err = self.run_mock(
            make_response(
                strategy="direct_edit",
                lanes=["opencode", "goat"],
                lane="goat",
                lane_conf=0.95,
                high=0.9,
                high_conf=0.95,
            )
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(artifact["implementation_strategy"], "plan_then_build")
        self.assertEqual(artifact["chosen_lane"], "opencode")
        self.assertTrue(artifact["high_risk_change"])
        self.assertIn("high_risk_change", artifact["fallback"]["reasons"])
        self.assertEqual(artifact["fallback"]["reason"], "high_risk_change")
        self.assertIn("lane_strongest_eligible", artifact["fallback"]["actions"])
        self.assertIn("strategy_plan_then_build", artifact["fallback"]["actions"])

    def test_high_risk_with_material_ambiguity_needs_clarification(self) -> None:
        code, artifact, err = self.run_mock(
            make_response(
                strategy="direct_edit",
                lanes=["opencode", "goat"],
                lane="goat",
                lane_conf=0.95,
                high=0.9,
                high_conf=0.95,
                ambiguous=0.85,
                ambiguity_conf=0.95,
            )
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(artifact["implementation_strategy"], "needs_clarification")
        self.assertEqual(artifact["chosen_lane"], "opencode")
        self.assertIn("material_ambiguity", artifact["fallback"]["reasons"])
        self.assertIn("strategy_needs_clarification", artifact["fallback"]["actions"])

    def test_low_confidence_material_ambiguity_is_conservatively_true(self) -> None:
        code, artifact, err = self.run_mock(
            make_response(
                strategy="direct_edit",
                lanes=["opencode", "goat"],
                lane="goat",
                lane_conf=0.95,
                ambiguous=0.1,
                ambiguity_conf=0.4,
            )
        )
        self.assertEqual(code, 0, err)
        self.assertTrue(artifact["material_ambiguity"])
        self.assertEqual(artifact["implementation_strategy"], "needs_clarification")
        self.assertIn("low_confidence_material_ambiguity", artifact["fallback"]["reasons"])

    def test_low_confidence_high_risk_is_conservatively_true(self) -> None:
        code, artifact, err = self.run_mock(
            make_response(
                strategy="direct_edit",
                lanes=["opencode", "goat"],
                lane="goat",
                lane_conf=0.95,
                high=0.1,
                high_conf=0.4,
            )
        )
        self.assertEqual(code, 0, err)
        self.assertTrue(artifact["high_risk_change"])
        self.assertEqual(artifact["implementation_strategy"], "plan_then_build")
        self.assertEqual(artifact["chosen_lane"], "opencode")
        self.assertIn("low_confidence_high_risk_change", artifact["fallback"]["reasons"])

    def test_low_confidence_complexity_falls_back_to_plan_then_build(self) -> None:
        code, artifact, err = self.run_mock(
            make_response(
                strategy="direct_edit",
                lanes=["opencode", "goat"],
                lane="goat",
                lane_conf=0.95,
                complexity=2.0,
                complexity_conf=0.5,
            )
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(artifact["implementation_strategy"], "plan_then_build")
        self.assertEqual(artifact["chosen_lane"], "goat")
        self.assertIn("low_confidence_complexity", artifact["fallback"]["reasons"])

    def test_model_needs_clarification_is_preserved(self) -> None:
        code, artifact, err = self.run_mock(
            make_response(
                strategy="needs_clarification",
                strategy_conf=0.95,
                lanes=["opencode", "goat"],
                lane="opencode",
                lane_conf=0.95,
            )
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(artifact["implementation_strategy"], "needs_clarification")
        self.assertFalse(artifact["fallback"]["triggered"])

    def test_custom_threshold_controls_fallback(self) -> None:
        response = make_response(
            strategy="direct_edit",
            strategy_conf=0.6,
            lanes=["opencode", "goat"],
            lane="goat",
            lane_conf=0.6,
        )
        code, artifact, err = self.run_mock(
            response, extra_args=["--threshold", "0.5"]
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(artifact["implementation_strategy"], "direct_edit")
        self.assertEqual(artifact["chosen_lane"], "goat")
        self.assertFalse(artifact["fallback"]["triggered"])
        self.assertEqual(artifact["threshold"], 0.5)

    def test_machine_gate_chooser_survives_model_fallbacks(self) -> None:
        lanes = [
            {"name": "opencode", "strength": 30, "exhausted": True},
            {"name": "goat", "strength": 20},
        ]
        response = make_response(
            strategy="direct_edit",
            high=0.9,
            high_conf=0.95,
        )
        code, artifact, err = self.run_mock(response, lanes=lanes)
        self.assertEqual(code, 0, err)
        self.assertEqual(artifact["chooser"], "machine-gate")
        self.assertEqual(artifact["chosen_lane"], "goat")
        self.assertEqual(artifact["implementation_strategy"], "plan_then_build")


class FailClosedTests(BoxAutoTestCase):
    def test_missing_api_key_fails_closed_before_network(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        calls: list = []
        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes)],
            env=base_env(),
            transport=self.capture_transport(make_response(), calls=calls),
        )
        self.assertEqual(code, 2)
        self.assertEqual(out, "")
        self.assertIn("GEMINI_API_KEY", err)
        self.assertIn("--dry-run", err)
        self.assertEqual(calls, [])

    def test_api_http_error_fails_closed_without_leaking_key(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes)],
            env=base_env(GEMINI_API_KEY="super-secret-value"),
            transport=self.capture_transport(status=500, body=b"{}"),
        )
        self.assertEqual(code, 1)
        self.assertEqual(out, "")
        self.assertIn("HTTP 500", err)
        self.assertNotIn("super-secret-value", err)
        self.assertNotIn("super-secret-value", out)

    def test_api_network_error_and_bad_json_fail_closed(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes)],
            env=base_env(GEMINI_API_KEY="secret-value"),
            transport=self.capture_transport(error=urllib.error.URLError("offline")),
        )
        self.assertEqual(code, 1)
        self.assertEqual(out, "")
        self.assertIn("Decisions API call failed", err)
        self.assertNotIn("secret-value", err)

        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes)],
            env=base_env(GEMINI_API_KEY="secret-value"),
            transport=self.capture_transport(status=200, body=b"not-json"),
        )
        self.assertEqual(code, 1)
        self.assertEqual(out, "")
        self.assertIn("not valid JSON", err)

    def test_default_transport_handles_http_error(self) -> None:
        request = urllib.request.Request("https://example.test/decisions", method="POST")
        http_error = urllib.error.HTTPError(
            "https://example.test/decisions", 503, "unavailable", {}, io.BytesIO(b"{}")
        )

        def raise_http_error(*_args, **_kwargs):
            raise http_error

        original = urllib.request.urlopen
        urllib.request.urlopen = raise_http_error
        try:
            status, body = box_auto.DecisionsClient._default_transport(request, 5.0)
        finally:
            urllib.request.urlopen = original
        self.assertEqual(status, 503)
        self.assertEqual(body, b"{}")

    def test_malformed_mock_response_fails_closed(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        response = self.mock_response_file({"answers": {}})
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--mock-response",
                str(response),
            ],
            env=base_env(),
        )
        self.assertEqual(code, 1)
        self.assertEqual(out, "")
        self.assertIn("missing answer", err)

    def test_missing_mock_response_file_fails_closed(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--mock-response",
                str(self.tmp / "missing.json"),
            ],
            env=base_env(),
        )
        self.assertEqual(code, 1)
        self.assertEqual(out, "")
        self.assertIn("not readable", err)

    def test_invalid_issue_inputs_fail_closed(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        bad_cases = [
            ("malformed", "{not json"),
            ("not object", "[]"),
            ("missing title", json.dumps({"body": "x"})),
            ("empty title", json.dumps({"title": "  ", "body": "x"})),
            ("missing body", json.dumps({"title": "x"})),
            ("bad body", json.dumps({"title": "x", "body": 3})),
            ("bad comments", json.dumps({"title": "x", "body": "", "comments": "no"})),
            ("bad labels", json.dumps({"title": "x", "body": "", "labels": [3]})),
        ]
        for label, text in bad_cases:
            with self.subTest(label=label):
                path = self.tmp / "bad-issue.json"
                path.write_text(text, encoding="utf-8")
                code, out, err = self.run_main(
                    [
                        "--issue-file",
                        str(path),
                        "--lanes-file",
                        str(lanes),
                        "--dry-run",
                    ],
                    env=base_env(),
                )
                self.assertEqual(code, 2)
                self.assertEqual(out, "")
                self.assertIn("box-auto:", err)

    def test_invalid_lane_config_fails_closed(self) -> None:
        issue = self.issue_file()
        bad_configs = [
            ("malformed", "{not json"),
            ("empty", json.dumps({"lanes": []})),
            ("duplicate", json.dumps({"lanes": [{"name": "a"}, {"name": "a"}]})),
            ("bad name", json.dumps({"lanes": [{"name": "bad name"}]})),
            ("bad strength", json.dumps({"lanes": [{"name": "a", "strength": -1}]})),
            ("bad window", json.dumps({"lanes": [{"name": "a", "peak_restricted": True, "peak_windows": [{"start": "25:00", "end": "26:00"}]}]})),
            ("unknown key", json.dumps({"lanes": [{"name": "a", "bogus": True}]})),
            ("bad timezone", json.dumps({"timezone": "Mars/Olympus", "lanes": [{"name": "a"}]})),
        ]
        for label, text in bad_configs:
            with self.subTest(label=label):
                path = self.tmp / "bad-lanes.json"
                path.write_text(text, encoding="utf-8")
                code, out, err = self.run_main(
                    [
                        "--issue-file",
                        str(issue),
                        "--lanes-file",
                        str(path),
                        "--dry-run",
                    ],
                    env=base_env(),
                )
                self.assertEqual(code, 2)
                self.assertEqual(out, "")
                self.assertIn("box-auto:", err)

    def test_invalid_cli_options_fail_closed(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        base = ["--issue-file", str(issue), "--lanes-file", str(lanes), "--dry-run"]
        cases = [
            (["--threshold", "1.5"], "--threshold"),
            (["--threshold", "nope"], "--threshold"),
            (["--timeout", "0"], "--timeout"),
            (["--availability", "nope=exhausted"], "unknown lane"),
            (["--availability", "opencode=maybe"], "state must be"),
            (["--quota", "nope=1"], "unknown lane"),
            (["--quota", "opencode=abc"], "--quota value"),
            (["--repo", "not-a-repo"], "--repo"),
            (["--issue", "290"], "--issue requires --repo"),
            (["--now", "yesterday"], "--now"),
            (["--unknown-flag"], "unrecognized arguments"),
        ]
        for extra, expected in cases:
            with self.subTest(extra=extra):
                code, out, err = self.run_main(base + extra, env=base_env())
                self.assertEqual(code, 2)
                self.assertEqual(out, "")
                self.assertIn(expected, err)

    def test_missing_issue_source_and_both_sources_fail(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        code, out, err = self.run_main(
            ["--lanes-file", str(lanes), "--dry-run"], env=base_env()
        )
        self.assertEqual(code, 2)
        self.assertIn("provide --issue-file", err)

        issue = self.issue_file()
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--repo",
                "example/repo",
                "--issue",
                "290",
                "--lanes-file",
                str(lanes),
                "--dry-run",
            ],
            env=base_env(),
        )
        self.assertEqual(code, 2)
        self.assertIn("use either", err)

    def test_required_label_check_is_read_only_and_fails_closed(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file(labels=[{"name": "other"}])
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--dry-run",
                "--require-label",
                "box-auto",
            ],
            env=base_env(),
        )
        self.assertEqual(code, 2)
        self.assertEqual(out, "")
        self.assertIn("missing required label: box-auto", err)


class GitHubFetchAndOutputTests(BoxAutoTestCase):
    def make_gh_stub(self, *, exit_code: int = 0, payload: object | None = None) -> tuple[Path, Path]:
        stub_dir = self.tmp / "bin"
        stub_dir.mkdir()
        log = self.tmp / "gh.log"
        payload_path = self.tmp / "gh-payload.json"
        if payload is None:
            payload = {
                "number": 290,
                "title": "Fetched box-auto issue",
                "body": "Body from gh.",
                "comments": [{"body": "A comment", "author": {"login": "operator"}}],
                "labels": [{"name": "box-auto"}],
                "url": "https://example.test/example/repo/issues/290",
                "state": "OPEN",
            }
        payload_path.write_text(json.dumps(payload), encoding="utf-8")
        gh = stub_dir / "gh"
        gh.write_text(
            "#!/bin/sh\n"
            f"printf '%s\\n' \"$*\" >> {log}\n"
            f"if [ {exit_code} -ne 0 ]; then printf 'gh failed\\n' >&2; exit {exit_code}; fi\n"
            f"cat {payload_path}\n",
            encoding="utf-8",
        )
        gh.chmod(0o755)
        return stub_dir, log

    def test_repo_and_issue_fetch_uses_only_read_only_gh_issue_view(self) -> None:
        stub_dir, log = self.make_gh_stub()
        lanes = self.lanes_file(self.default_lanes())
        env = base_env(PATH=f"{stub_dir}:{os.environ.get('PATH', '')}")
        code, out, err = self.run_main(
            [
                "--repo",
                "example/repo",
                "--issue",
                "290",
                "--lanes-file",
                str(lanes),
                "--dry-run",
            ],
            env=env,
        )
        self.assertEqual(code, 0, err)
        artifact = json.loads(out)
        self.assertEqual(artifact["issue"]["repo"], "example/repo")
        self.assertEqual(artifact["issue"]["number"], 290)
        self.assertEqual(artifact["issue"]["title"], "Fetched box-auto issue")
        self.assertEqual(artifact["issue"]["labels"], ["box-auto"])
        self.assertEqual(artifact["issue"]["comment_count"], 1)
        logged = log.read_text(encoding="utf-8").strip().splitlines()
        self.assertEqual(len(logged), 1)
        self.assertTrue(logged[0].startswith("issue view 290 --repo example/repo --json "))
        self.assertNotIn("edit", logged[0])
        self.assertNotIn("close", logged[0])
        self.assertNotIn("merge", logged[0])

    def test_gh_failure_fails_closed(self) -> None:
        stub_dir, _ = self.make_gh_stub(exit_code=1)
        lanes = self.lanes_file(self.default_lanes())
        env = base_env(PATH=f"{stub_dir}:{os.environ.get('PATH', '')}")
        code, out, err = self.run_main(
            [
                "--repo",
                "example/repo",
                "--issue",
                "290",
                "--lanes-file",
                str(lanes),
                "--dry-run",
            ],
            env=env,
        )
        self.assertEqual(code, 1)
        self.assertEqual(out, "")
        self.assertIn("gh issue view failed", err)

    def test_missing_gh_fails_closed(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        code, out, err = self.run_main(
            [
                "--repo",
                "example/repo",
                "--issue",
                "290",
                "--lanes-file",
                str(lanes),
                "--dry-run",
            ],
            env=base_env(PATH=str(self.tmp / "empty-bin")),
        )
        self.assertEqual(code, 1)
        self.assertEqual(out, "")
        self.assertIn("missing required command: gh", err)

    def test_issue_repository_object_is_normalized(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file(
            repository={"full_name": "example/repo", "default_branch": "main"},
            repo_metadata=None,
        )
        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes), "--dry-run"],
            env=base_env(),
        )
        self.assertEqual(code, 0, err)
        artifact = json.loads(out)
        self.assertEqual(artifact["issue"]["repo"], "example/repo")
        self.assertIn("Repository: example/repo", artifact["request"]["input"])
        self.assertIn("Repository metadata:", artifact["request"]["input"])
        self.assertIn('"default_branch": "main"', artifact["request"]["input"])

    def test_dry_run_multiple_lanes_has_no_fabricated_lane(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        calls: list = []
        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes), "--dry-run"],
            env=base_env(),
            transport=self.capture_transport(make_response(), calls=calls),
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(calls, [])
        artifact = json.loads(out)
        self.assertTrue(artifact["dry_run"])
        self.assertFalse(artifact["decision_complete"])
        self.assertFalse(artifact["api"]["called"])
        self.assertEqual(artifact["chooser"], "decision-model")
        self.assertIsNone(artifact["chosen_lane"])
        self.assertIsNone(artifact["implementation_strategy"])
        self.assertEqual(artifact["request"]["model"], "gemini-decision-2")
        self.assertIn("selected_lane", artifact["request"]["questions"])
        self.assertIn("Status: dry run", artifact["summary_markdown"])

    def test_dry_run_single_lane_uses_machine_gate_and_skips_lane_question(self) -> None:
        lanes = self.lanes_file(
            [
                {"name": "opencode", "strength": 30, "exhausted": True},
                {"name": "goat", "strength": 20},
            ]
        )
        issue = self.issue_file()
        code, out, err = self.run_main(
            ["--issue-file", str(issue), "--lanes-file", str(lanes), "--dry-run"],
            env=base_env(),
        )
        self.assertEqual(code, 0, err)
        artifact = json.loads(out)
        self.assertEqual(artifact["chooser"], "machine-gate")
        self.assertEqual(artifact["chosen_lane"], "goat")
        self.assertNotIn("selected_lane", artifact["request"]["questions"])
        self.assertFalse(artifact["decision_complete"])

    def test_dry_run_with_mock_response_completes_decision(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        response = self.mock_response_file(
            make_response(lanes=["opencode", "goat"], lane="opencode")
        )
        code, out, err = self.run_main(
            [
                "--issue-file",
                str(issue),
                "--lanes-file",
                str(lanes),
                "--dry-run",
                "--mock-response",
                str(response),
            ],
            env=base_env(),
        )
        self.assertEqual(code, 0, err)
        artifact = json.loads(out)
        self.assertTrue(artifact["dry_run"])
        self.assertTrue(artifact["decision_complete"])
        self.assertTrue(artifact["api"]["mock"])
        self.assertEqual(artifact["chosen_lane"], "opencode")

    def test_json_markdown_and_file_outputs(self) -> None:
        lanes = self.lanes_file(self.default_lanes())
        issue = self.issue_file()
        response = self.mock_response_file(
            make_response(
                strategy="direct_edit",
                lanes=["opencode", "goat"],
                lane="goat",
                lane_conf=0.95,
                high=0.9,
                high_conf=0.95,
            )
        )
        json_out = self.tmp / "out" / "decision.json"
        markdown_out = self.tmp / "out" / "summary.md"
        args = [
            "--issue-file",
            str(issue),
            "--lanes-file",
            str(lanes),
            "--mock-response",
            str(response),
            "--json-out",
            str(json_out),
            "--markdown-out",
            str(markdown_out),
        ]
        code, out, err = self.run_main(args + ["--format", "both"], env=base_env())
        self.assertEqual(code, 0, err)
        self.assertIn('"chooser": "decision-model"', out)
        self.assertIn("# box-auto decision", out)
        artifact = json.loads(json_out.read_text(encoding="utf-8"))
        self.assertEqual(artifact["chosen_lane"], "opencode")
        self.assertEqual(artifact["implementation_strategy"], "plan_then_build")
        markdown = markdown_out.read_text(encoding="utf-8")
        self.assertIn("- Chooser: decision-model", markdown)
        self.assertIn("- Chosen lane: opencode", markdown)
        self.assertIn("- Implementation strategy: plan_then_build", markdown)
        self.assertIn("- Fallback: high_risk_change", markdown)
        self.assertIn("box-auto: route one issue", markdown)
        self.assertNotIn("\u2014", markdown)
        self.assertNotIn("\u2013", markdown)

        code, out, err = self.run_main(args + ["--format", "markdown"], env=base_env())
        self.assertEqual(code, 0, err)
        self.assertTrue(out.startswith("# box-auto decision"))
        self.assertNotIn('"schema_version"', out)

        code, out, err = self.run_main(args, env=base_env())
        self.assertEqual(code, 0, err)
        parsed = json.loads(out)
        self.assertEqual(parsed["schema_version"], 1)
        self.assertIn("summary_markdown", parsed)

    def test_wrapper_script_help_runs(self) -> None:
        wrapper = SCRIPTS / "box-auto.sh"
        result = subprocess.run(
            [str(wrapper), "--help"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("box-auto", result.stdout)
        self.assertIn("--mock-response", result.stdout)
        self.assertIn("--dry-run", result.stdout)


if __name__ == "__main__":
    unittest.main()
