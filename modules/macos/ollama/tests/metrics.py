"""Usage: python3 modules/macos/ollama/tests/metrics.py — runs ../metrics.py with a fake clock, API, commands and log."""

import contextlib
import importlib.util
import io
import json
import os
import tempfile
import types
import unittest

SOURCE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "metrics.py")
spec = importlib.util.spec_from_file_location("ollama_metrics", SOURCE)
metrics = importlib.util.module_from_spec(spec)
spec.loader.exec_module(metrics)

MODEL = "gemma4:26b-mlx"
MACMON = {"gpu_active_ratio": 0.25, "gpu_power": 12.5, "sys_power": 60, "temp": {"gpu_temp_avg": 41.5}}
PS = {"models": [{"name": MODEL, "size": 19000000000, "context_length": 65536}]}


def gin(status, duration, address, path, method="POST"):
    return f'[GIN] 2027/01/02 - 01:39:13 | {status} | {duration:>12} | {address:>15} | {method:<8} "{path}"'


def slog(clock, message):
    return f"time=2026-12-30T{clock}+01:00 level=INFO source=client.go:1 {message}"


def starting(clock, model, port):
    return slog(clock, f'msg="starting mlx runner subprocess" model={model} port={port}')


def ready(clock, port):
    return slog(clock, f'msg="mlx runner is ready" port={port}')


class Case(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.dir = directory.name
        os.chmod(self.dir, 0o755)
        self.config = types.SimpleNamespace(
            log=self.path("ollama.log"),
            state=self.path("cache/state.json"),
            output=self.path("ollama.prom"),
            client_names=self.path("client-names"),
            owner_uid=os.getuid(),
            macmon="macmon",
            sysctl="sysctl",
            max_bytes=1 << 20,
        )
        self.now = 1000
        self.ps = PS
        self.commands = {"macmon": json.dumps(MACMON) + "\n", "sysctl": "1\n"}
        self.calls = []
        self.write("ollama.log", "")

    def path(self, name):
        return os.path.join(self.dir, name)

    def write(self, name, text, mode="w"):
        with open(self.path(name), mode, encoding="utf-8") as file:
            file.write(text)

    def append(self, *lines):
        self.write("ollama.log", "".join(line + "\n" for line in lines), "a")

    def fetch(self):
        if isinstance(self.ps, Exception):
            raise self.ps
        return self.ps

    def run_command(self, argv, timeout):
        self.calls.append(argv)
        answer = self.commands[argv[0]]
        if isinstance(answer, Exception):
            raise answer
        return answer

    def run_pass(self):
        """One pass; returns the series and keeps the job's own log in self.stderr."""
        with contextlib.redirect_stderr(io.StringIO()) as stderr:
            self.ok = metrics.run_pass(self.config, lambda: self.now, self.fetch, self.run_command)
        self.stderr = stderr.getvalue()
        with open(self.config.output, encoding="utf-8") as file:
            self.text = file.read()
        pairs = [line.rsplit(" ", 1) for line in self.text.splitlines() if not line.startswith("#")]
        self.assertEqual(len(pairs), len(dict(pairs)), "duplicate series")
        return {series.replace('engine="ollama",', "").replace('{engine="ollama"}', ""): float(v) for series, v in pairs}

    def started(self):
        """A first pass, after which appended lines count."""
        self.run_pass()


class System(Case):
    def test_all_readings(self):
        got = self.run_pass()
        self.assertTrue(self.ok)
        self.assertEqual(got["llm_metrics_api_up"], 1)
        self.assertEqual(got[f'llm_model_loaded{{model="{MODEL}"}}'], 1)
        self.assertEqual(got[f'llm_model_memory_bytes{{model="{MODEL}"}}'], 19000000000)
        self.assertEqual(got[f'llm_model_context_tokens{{model="{MODEL}"}}'], 65536)
        self.assertEqual(got["llm_host_memory_pressure"], 0)
        self.assertEqual(got["llm_metrics_macmon_up"], 1)
        self.assertEqual(got["llm_host_gpu_usage_ratio"], 0.25)
        self.assertEqual(got["llm_host_gpu_power_watts"], 12.5)
        self.assertEqual(got["llm_host_system_power_watts"], 60)
        self.assertEqual(got["llm_host_gpu_temperature_celsius"], 41.5)
        self.assertEqual(got["llm_metrics_last_success_timestamp_seconds"], 1000)
        self.assertEqual(got["llm_request_duration_seconds_count"], 0)
        self.assertEqual(got['llm_prompt_tokens_total{source="cached"}'], 0)
        self.assertIn(["macmon", "pipe", "-s", "1"], self.calls)
        self.assertEqual(os.stat(self.config.output).st_mode & 0o777, 0o644)
        self.assertFalse(os.path.exists(self.config.output + ".tmp"))

    def test_pressure_levels(self):
        for level, want in (("2\n", 1), ("4\n", 2)):
            self.commands["sysctl"] = level
            self.assertEqual(self.run_pass()["llm_host_memory_pressure"], want)
        self.commands["sysctl"] = OSError("no sysctl")
        got = self.run_pass()
        self.assertNotIn("llm_host_memory_pressure", got)
        self.assertEqual(got["llm_metrics_api_up"], 1)
        self.assertIn("memory pressure unreadable", self.stderr)

    def test_api_down_or_rubbish(self):
        for answer in (OSError("refused"), {"error": "x"}, {"models": [{"name": 1, "size": "x"}]}):
            self.ps = answer
            got = self.run_pass()
            self.assertEqual(got["llm_metrics_api_up"], 0)
            self.assertFalse([series for series in got if series.startswith("llm_model_")])
            self.assertEqual(got["llm_metrics_macmon_up"], 1)
            self.assertIn("API unusable", self.stderr)

    def test_macmon_missing_failing_or_rubbish(self):
        for answer in (FileNotFoundError("macmon"), TimeoutError(), "not json", "[1]", '{"gpu_power": "much"}', ""):
            self.commands["macmon"] = answer
            got = self.run_pass()
            self.assertEqual(got["llm_metrics_macmon_up"], 0, answer)
            self.assertFalse([series for series in got if series.startswith("llm_host_gpu")])
            self.assertNotIn("llm_host_system_power_watts", got)
            self.assertEqual((got["llm_metrics_api_up"], got["llm_host_memory_pressure"]), (1, 0))
            self.assertTrue(self.ok)

    def test_macmon_without_a_temperature(self):
        self.commands["macmon"] = json.dumps({**MACMON, "temp": {"gpu_temp_avg": None}})
        got = self.run_pass()
        self.assertEqual(got["llm_metrics_macmon_up"], 1)
        self.assertEqual(got["llm_host_gpu_power_watts"], 12.5)
        self.assertNotIn("llm_host_gpu_temperature_celsius", got)

    def test_model_names_are_escaped_and_capped(self):
        names = ['a"b\\c\nd', *(f"m{i}" for i in range(31))]
        self.ps = {"models": [{"name": name, "size": 1, "context_length": i} for i, name in enumerate(names)]}
        got = self.run_pass()
        self.assertIn('model="a\\"b\\\\c\\nd"', self.text)
        self.assertEqual(len([s for s in got if s.startswith("llm_model_loaded")]), 31)
        self.assertEqual(got['llm_model_memory_bytes{model="other"}'], 2)
        self.assertEqual(got['llm_model_context_tokens{model="other"}'], 31)


class Log(Case):
    def test_first_pass_starts_at_the_end(self):
        self.append(gin(200, "1s", "127.0.0.1", "/api/chat"))
        self.assertEqual(self.run_pass()["llm_request_duration_seconds_count"], 0)
        self.append(gin(200, "1s", "127.0.0.1", "/api/chat"))
        self.assertEqual(self.run_pass()["llm_request_duration_seconds_count"], 1)

    def test_requests_clients_and_histogram(self):
        self.write("client-names", "# clients\n192.0.2.7 laptop\n192.0.2.8 Bad_Name\n192.0.2.9\n")
        self.started()
        self.append(
            gin(200, "1m50s", "192.0.2.7", "/v1/chat/completions"),
            gin(404, "22.875µs", "192.0.2.8", "/v1/completions?key=secret"),
            gin(500, "1h2m3s", "192.0.2.99", "/v1/responses"),
            gin(200, "1s", "::1", "/v1/messages"),
            gin(200, "1.2s", "::ffff:192.0.2.7", "/api/generate"),
            gin(200, "5ms", "192.0.2.7", "/api/embed"),
            gin(200, "5ms", "127.0.0.1", "/v1/embeddings"),
            gin(200, "9s", "192.0.2.7", "/api/show"),
            gin(200, "9s", "192.0.2.7", "/api/chat", method="GET"),
            'time=x level=WARN msg="x" error="' + gin(200, "9s", "192.0.2.7", "/api/chat") + '"',
        )
        got = self.run_pass()
        self.assertEqual(got['llm_requests_total{client="laptop",status="2xx"}'], 2)
        self.assertEqual(got['llm_requests_total{client="other",status="4xx"}'], 1)
        self.assertEqual(got['llm_requests_total{client="other",status="5xx"}'], 1)
        self.assertEqual(got['llm_requests_total{client="local",status="2xx"}'], 1)
        self.assertEqual(got['llm_embedding_requests_total{client="laptop"}'], 1)
        self.assertEqual(got['llm_embedding_requests_total{client="local"}'], 1)
        buckets = {le: got[f'llm_request_duration_seconds_bucket{{le="{le}"}}'] for le in ("1", "2", "120", "+Inf")}
        self.assertEqual(buckets, {"1": 2, "2": 3, "120": 4, "+Inf": 5})
        self.assertEqual(got["llm_request_duration_seconds_count"], 5)
        self.assertAlmostEqual(got["llm_request_duration_seconds_sum"], 110 + 3723 + 1 + 1.2, places=3)
        with open(self.config.state, encoding="utf-8") as file:
            saved = file.read()
        for private in ("192.0.2", "secret"):
            self.assertNotIn(private, saved + self.text + self.stderr)

    def test_untrusted_client_file_means_other(self):
        self.started()
        for name, break_it in (
            ("writable", lambda: os.chmod(self.config.client_names, 0o666)),
            ("foreign", lambda: setattr(self.config, "owner_uid", os.getuid() + 1)),
            ("unreadable", lambda: (os.remove(self.config.client_names), os.mkdir(self.config.client_names, 0o755))),
        ):
            self.config.owner_uid = os.getuid()
            self.write("client-names", "192.0.2.7 laptop\n")
            os.chmod(self.config.client_names, 0o644)
            break_it()
            self.append(gin(200, "1s", "192.0.2.7", "/api/chat"))
            got = self.run_pass()
            self.assertNotIn('llm_requests_total{client="laptop",status="2xx"}', got, name)
            self.assertIn("client names file", self.stderr, name)
            self.assertTrue(self.ok)
        self.assertEqual(got['llm_requests_total{client="other",status="2xx"}'], 3)

    def test_prompt_tokens(self):
        self.started()
        self.append(
            slog("22:50:53.593", 'msg="cache hit" total=462 matched=343 cached=26 left=436'),
            slog("22:50:54.593", 'msg="cache miss" total=10 matched=0 cached=0 left=10'),
        )
        got = self.run_pass()
        self.assertEqual(got['llm_prompt_tokens_total{source="cached"}'], 26)
        self.assertEqual(got['llm_prompt_tokens_total{source="computed"}'], 446)

    def test_interleaved_starts_pair_by_port_across_passes(self):
        self.started()
        self.append(starting("22:00:00.000", MODEL, 1001), starting("22:00:01.000", "embeddinggemma", 1002))
        got = self.run_pass()
        self.assertEqual(got[f'llm_model_starts_total{{model="{MODEL}"}}'], 1)
        self.assertNotIn("llm_model_last_load_seconds", self.text)
        self.append(ready("22:00:03.500", 1002), ready("22:00:09.000", 1001), ready("22:00:10.000", 1003))
        got = self.run_pass()
        self.assertEqual(got[f'llm_model_last_load_seconds{{model="{MODEL}"}}'], 9)
        self.assertEqual(got['llm_model_last_load_seconds{model="embeddinggemma"}'], 2.5)

    def test_only_a_dead_runner_is_a_crash_restart(self):
        self.started()
        dead = (
            'msg="reloading model" reason="runner did not respond: Get \\"http://127.0.0.1:5/v1/status\\": EOF" '
            f"runner.name=registry.ollama.ai/library/{MODEL} runner.pid=45935"
        )
        other = 'msg="reloading model" reason="context changed" runner.name=registry.ollama.ai/library/x'
        self.append(slog("21:54:03.903", dead), slog("21:54:04.903", other))
        got = self.run_pass()
        self.assertEqual(got[f'llm_model_crash_restarts_total{{model="{MODEL}"}}'], 1)
        self.assertNotIn('llm_model_crash_restarts_total{model="x"}', got)
        self.assertNotIn("127.0.0.1", self.text)

    def test_partial_line_waits_for_its_end(self):
        self.started()
        line = gin(200, "1s", "127.0.0.1", "/api/chat")
        self.write("ollama.log", line[:30], "a")
        self.assertEqual(self.run_pass()["llm_request_duration_seconds_count"], 0)
        self.write("ollama.log", line[30:] + "\n", "a")
        self.assertEqual(self.run_pass()["llm_request_duration_seconds_count"], 1)

    def test_truncated_log_starts_over_and_counters_stay(self):
        self.started()
        self.append(*[gin(200, "1s", "127.0.0.1", "/api/chat")] * 3)
        self.run_pass()
        self.write("ollama.log", gin(200, "1s", "127.0.0.1", "/api/chat") + "\n")
        self.assertEqual(self.run_pass()["llm_request_duration_seconds_count"], 4)

    def test_reading_is_bounded_and_skips_an_overlong_line(self):
        self.started()
        line = gin(200, "1s", "127.0.0.1", "/api/chat")
        self.config.max_bytes = len(line) + 5
        self.append(line, line, "x" * 200, line)
        seen = [self.run_pass()["llm_request_duration_seconds_count"] for _ in range(8)]
        self.assertEqual((seen[0], seen[1], seen[-1]), (1, 2, 3))

    def test_broken_state_starts_afresh(self):
        self.started()
        for broken in ("{", "[]", '{"offset": 0}', json.dumps({**metrics.fresh_state(), "offset": -1}), json.dumps({**metrics.fresh_state(), "buckets": ["a"]})):
            self.append(gin(200, "1s", "127.0.0.1", "/api/chat"))
            self.write("cache/state.json", broken)
            got = self.run_pass()
            self.assertIn("state file unusable", self.stderr, broken)
            self.assertEqual(got["llm_request_duration_seconds_count"], 0)
            self.append(gin(200, "1s", "127.0.0.1", "/api/chat"))
            self.assertEqual(self.run_pass()["llm_request_duration_seconds_count"], 1)

    def test_unreadable_log_keeps_the_last_success(self):
        self.started()
        os.remove(self.config.log)
        self.now = 2000
        got = self.run_pass()
        self.assertFalse(self.ok)
        self.assertEqual(got["llm_metrics_last_success_timestamp_seconds"], 1000)
        self.assertEqual(got["llm_metrics_api_up"], 1)
        self.assertIn("log unreadable", self.stderr)

    def test_unsaved_state_keeps_the_last_success(self):
        self.started()
        os.mkdir(self.config.state + ".tmp")
        self.now = 2000
        got = self.run_pass()
        self.assertFalse(self.ok)
        self.assertEqual(got["llm_metrics_last_success_timestamp_seconds"], 1000)
        self.assertIn("state not saved", self.stderr)


class CommandLine(Case):
    def test_unwritable_output_fails_without_a_traceback(self):
        argv = [f"--{name}={self.path(name)}" for name in ("log", "state", "client-names", "macmon", "sysctl")]
        argv += [f"--output={self.path('missing/ollama.prom')}", "--api-url=not-a-url"]
        self.write("log", "")
        with contextlib.redirect_stderr(io.StringIO()) as stderr:
            self.assertEqual(metrics.main(argv), 1)
        self.assertIn("pass failed (FileNotFoundError)", stderr.getvalue())
        self.assertNotIn("Traceback", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
