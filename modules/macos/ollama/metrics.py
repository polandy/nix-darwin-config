"""One pass of `ollama-metrics`: Ollama's API and log plus system readings, written as a node_exporter textfile."""

import argparse
import datetime
import ipaddress
import json
import math
import os
import re
import stat
import subprocess
import sys
import time
import urllib.request

ENGINE = "ollama"
OTHER = "other"
LOCAL = "local"
MAX_MODELS = 30
MAX_PENDING_STARTS = 16
MAX_BYTES_PER_PASS = 4 * 1024 * 1024
API_TIMEOUT_SECONDS = 5
SYSCTL_TIMEOUT_SECONDS = 5
MACMON_TIMEOUT_SECONDS = 10
BUCKETS = (1, 2, 5, 10, 30, 60, 120, 300, 600, 1800)
PRESSURE_LEVELS = {"1": 0, "2": 1, "4": 2}
TOKEN_SOURCES = ("cached", "computed")
REQUEST_PATHS = frozenset(
    "/v1/chat/completions /v1/completions /v1/responses /v1/messages /api/chat /api/generate".split()
)
EMBEDDING_PATHS = frozenset("/v1/embeddings /api/embed /api/embeddings".split())
MODEL_PREFIXES = ("registry.ollama.ai/library/", "registry.ollama.ai/")
CLIENT_NAME = re.compile(r"[a-z0-9-]+")

# All patterns are anchored at the line start, so text quoted inside another line never counts.
GIN = re.compile(r'\[GIN\] \S+ - \S+ \|\s*(\d{3}) \|\s*(\S+) \|\s*(\S+) \|\s*POST\s+"([^"]*)"')
SLOG = r"time=(\S+) level=\S+ source=\S+ "
VALUE = r'(?:"((?:[^"\\]|\\.)*)"|(\S+))'
CACHE = re.compile(SLOG + r'msg="cache (?:hit|miss)" (.*)')
START = re.compile(SLOG + r'msg="starting mlx runner subprocess" model=' + VALUE + r" port=(\d+)")
READY = re.compile(SLOG + r'msg="mlx runner is ready" port=(\d+)')
CRASH = re.compile(
    SLOG + r'msg="reloading model" reason="runner did not respond: (?:[^"\\]|\\.)*".*? runner\.name=' + VALUE
)
DURATION_PART = re.compile(r"(\d+(?:\.\d+)?)(h|ms|m|s|\u00b5s|\u03bcs|us|ns)")
DURATION_UNITS = {"h": 3600, "m": 60, "s": 1, "ms": 1e-3, "us": 1e-6, "\u00b5s": 1e-6, "\u03bcs": 1e-6, "ns": 1e-9}

# macmon's field (path in its JSON) behind each series.
MACMON_FIELDS = (
    ("llm_host_gpu_usage_ratio", ("gpu_active_ratio",), "Share of the sample the GPU was busy."),
    ("llm_host_gpu_power_watts", ("gpu_power",), "GPU power."),
    ("llm_host_system_power_watts", ("sys_power",), "Power of the whole system."),
    ("llm_host_gpu_temperature_celsius", ("temp", "gpu_temp_avg"), "Average GPU temperature."),
)


def log(message):
    """Write one line of the job's own log: fixed texts and error types only, never data."""
    print(time.strftime("%F %T"), message, file=sys.stderr)


def fresh_state():
    """The counters of a job that has never run."""
    return {
        "offset": None,
        "inode": None,
        "last_success": 0,
        "requests": {},
        "embeddings": {},
        "buckets": [0] * (len(BUCKETS) + 1),
        "duration_sum": 0,
        "tokens": {source: 0 for source in TOKEN_SOURCES},
        "starts": {},
        "load_seconds": {},
        "crashes": {},
        "pending": {},
        "models": [],
    }


def check_state(state):
    """Raise ValueError unless `state` has the shape of fresh_state()."""

    def number(value):
        return type(value) in (int, float) and math.isfinite(value)

    def counters(value):
        return isinstance(value, dict) and all(number(v) for v in value.values())

    valid = (
        isinstance(state, dict)
        and state.keys() == fresh_state().keys()
        and all(state[key] is None or type(state[key]) is int and state[key] >= 0 for key in ("offset", "inode"))
        and number(state["last_success"])
        and number(state["duration_sum"])
        and all(counters(state[key]) for key in ("embeddings", "tokens", "starts", "load_seconds", "crashes"))
        and state["tokens"].keys() == set(TOKEN_SOURCES)
        and isinstance(state["requests"], dict)
        and all(counters(v) for v in state["requests"].values())
        and isinstance(state["buckets"], list)
        and len(state["buckets"]) == len(BUCKETS) + 1
        and all(number(v) for v in state["buckets"])
        and isinstance(state["models"], list)
        and all(isinstance(v, str) for v in state["models"])
        and isinstance(state["pending"], dict)
        and all(
            isinstance(v, list) and len(v) == 2 and isinstance(v[0], str) and number(v[1])
            for v in state["pending"].values()
        )
    )
    if not valid:
        raise ValueError("unexpected shape")


def load_state(path):
    """The saved state; a missing or broken file is logged and starts afresh."""
    try:
        with open(path, encoding="utf-8") as file:
            state = json.load(file)
        check_state(state)
        return state
    except FileNotFoundError:
        log("no state file; starting at the end of Ollama's log")
    except (OSError, ValueError, RecursionError) as error:
        log(f"state file unusable ({type(error).__name__}); starting afresh")
    return fresh_state()


def write_atomically(path, text):
    """Replace `path` by a complete file that everyone may read and only the owner may write."""
    temporary = path + ".tmp"
    with open(temporary, "w", encoding="utf-8") as file:
        os.fchmod(file.fileno(), 0o644)
        file.write(text)
    os.replace(temporary, path)


def read_client_names(path, owner_uid):
    """Address to client name; empty unless the file and its directory are only the owner's to write."""
    names = {}
    try:
        for checked in (path, os.path.dirname(path) or "."):
            info = os.stat(checked)
            if info.st_uid != owner_uid or info.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
                log("client names file ignored: not owned by root or writable by others")
                return {}
        with open(path, encoding="utf-8", errors="replace") as file:
            for line in file:
                parts = line.split("#", 1)[0].split()
                if len(parts) != 2:
                    continue
                address = parse_address(parts[0])
                if address is not None:
                    names[address] = parts[1] if CLIENT_NAME.fullmatch(parts[1]) else OTHER
    except FileNotFoundError:
        pass
    except OSError as error:
        log(f"client names file unreadable ({type(error).__name__})")
        return {}
    return names


def parse_address(text):
    """The address, an IPv4-mapped one as IPv4; None when `text` is none."""
    try:
        address = ipaddress.ip_address(text)
    except ValueError:
        return None
    return getattr(address, "ipv4_mapped", None) or address


def client_of(text, names):
    """The client label of a log address."""
    address = parse_address(text)
    if address is None:
        return OTHER
    return LOCAL if address.is_loopback else names.get(address, OTHER)


def parse_duration(text):
    """Seconds of a Go duration such as 1h2m3s or 22.875us; None when it is none."""
    parts = DURATION_PART.findall(text)
    if not parts or "".join(number + unit for number, unit in parts) != text:
        return None
    return sum(float(number) * DURATION_UNITS[unit] for number, unit in parts)


def parse_time(text):
    """Epoch seconds of a log timestamp; None when it is none."""
    try:
        return datetime.datetime.fromisoformat(text).timestamp()
    except ValueError:
        return None


def model_label(state, name):
    """The model label; past MAX_MODELS different names the rest is "other"."""
    for prefix in MODEL_PREFIXES:
        if name.startswith(prefix):
            name = name[len(prefix):]
            break
    if name not in state["models"]:
        if len(state["models"]) >= MAX_MODELS:
            return OTHER
        state["models"].append(name)
    return name


def add(counters, key, amount=1):
    """Raise one counter of a dict."""
    counters[key] = counters.get(key, 0) + amount


def count_line(state, line, names):
    """Add what one log line says to the counters; every other line is ignored."""
    if match := GIN.match(line):
        status, duration, address, path = match.groups()
        path = path.split("?", 1)[0]
        if path in EMBEDDING_PATHS:
            add(state["embeddings"], client_of(address, names))
            return
        seconds = parse_duration(duration)
        if path not in REQUEST_PATHS or status[0] not in "245" or seconds is None:
            return
        add(state["requests"].setdefault(client_of(address, names), {}), status[0] + "xx")
        state["buckets"][sum(seconds > bound for bound in BUCKETS)] += 1
        state["duration_sum"] += seconds
    elif match := CACHE.match(line):
        fields = dict(re.findall(r"(?<!\S)(cached|left)=(\d+)(?!\S)", match[2]))
        add(state["tokens"], "cached", int(fields.get("cached", 0)))
        add(state["tokens"], "computed", int(fields.get("left", 0)))
    elif match := START.match(line):
        model = model_label(state, match[2] if match[2] is not None else match[3])
        add(state["starts"], model)
        started = parse_time(match[1])
        pending = state["pending"]
        pending.pop(match[4], None)
        if started is not None:
            pending[match[4]] = [model, started]
        while len(pending) > MAX_PENDING_STARTS:
            del pending[next(iter(pending))]
    elif match := READY.match(line):
        start = state["pending"].pop(match[2], None)
        ready = parse_time(match[1])
        if start and ready is not None and ready >= start[1]:
            state["load_seconds"][start[0]] = round(ready - start[1], 3)
    elif match := CRASH.match(line):
        add(state["crashes"], model_label(state, match[2] if match[2] is not None else match[3]))


def read_new_lines(state, path, limit):
    """The complete lines appended since the last pass; the first pass starts at the end."""
    with open(path, "rb") as file:
        info = os.fstat(file.fileno())
        offset = state["offset"]
        if offset is None:
            state.update(offset=info.st_size, inode=info.st_ino)
            return []
        # Rotation truncates in place; another inode means a new file.
        if info.st_ino != state["inode"] or info.st_size < offset:
            offset = 0
        file.seek(offset)
        chunk = file.read(limit)
    end = chunk.rfind(b"\n") + 1
    # A line longer than a whole pass is skipped, or the job would stay on it for ever.
    if not end and len(chunk) == limit:
        end = limit
    state.update(offset=offset + end, inode=info.st_ino)
    return chunk[:end].decode("utf-8", "replace").split("\n")


def loaded_models(state, fetch):
    """Model label to [bytes, context tokens or None]; None when the API gives no usable answer."""
    try:
        models = {}
        for entry in fetch()["models"]:
            name, size, context = entry["name"], entry["size"], entry.get("context_length")
            if not isinstance(name, str) or type(size) is not int or not (context is None or type(context) is int):
                raise ValueError("unexpected types")
            # Several models can share the label "other".
            total = models.setdefault(model_label(state, name), [0, None])
            total[0] += size
            if context is not None:
                total[1] = max(total[1] or 0, context)
        return models
    except Exception as error:  # Whatever the API does, the other readings go on.
        log(f"API unusable ({type(error).__name__})")
        return None


def memory_pressure(run, sysctl):
    """0 normal, 1 warning, 2 critical; None when unreadable."""
    try:
        output = run([sysctl, "-n", "kern.memorystatus_vm_pressure_level"], SYSCTL_TIMEOUT_SECONDS)
        return PRESSURE_LEVELS[output.strip()]
    except Exception as error:
        log(f"memory pressure unreadable ({type(error).__name__})")
        return None


def macmon_readings(run, macmon):
    """Series name to value from one macmon sample; empty when it fails."""
    try:
        sample = json.loads(run([macmon, "pipe", "-s", "1"], MACMON_TIMEOUT_SECONDS).strip().split("\n")[0])
        readings = {}
        for series, keys, _ in MACMON_FIELDS:
            value = sample
            for key in keys:
                value = value.get(key) if isinstance(value, dict) else None
            if type(value) in (int, float) and math.isfinite(value):
                readings[series] = value
        if not readings:
            raise ValueError("no known field")
        return readings
    except Exception as error:
        log(f"macmon unusable ({type(error).__name__})")
        return {}


def escape(value):
    """A label value in the text exposition format."""
    return value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def render(state, models, pressure, readings):
    """The textfile's content."""
    out = []

    def sample(series, value, **labels):
        pairs = ",".join(f'{key}="{escape(text)}"' for key, text in {"engine": ENGINE, **labels}.items())
        out.append(f"{series}{{{pairs}}} {value}")

    def family(series, kind, description):
        out.append(f"# HELP {series} {description}")
        out.append(f"# TYPE {series} {kind}")

    def metric(series, kind, description, samples):
        if samples:
            family(series, kind, description)
            for value, labels in samples:
                sample(series, value, **labels)

    def by_model(series, kind, description, values):
        metric(series, kind, description, [(value, {"model": model}) for model, value in sorted(values.items())])

    metric("llm_metrics_api_up", "gauge", "Whether /api/ps answered.", [(int(models is not None), {})])
    models = models or {}
    by_model("llm_model_loaded", "gauge", "Loaded models.", dict.fromkeys(models, 1))
    by_model("llm_model_memory_bytes", "gauge", "Memory of a loaded model.", {m: v[0] for m, v in models.items()})
    context = {m: v[1] for m, v in models.items() if v[1] is not None}
    by_model("llm_model_context_tokens", "gauge", "Context window of a loaded model.", context)
    if pressure is not None:
        metric("llm_host_memory_pressure", "gauge", "0 normal, 1 warning, 2 critical.", [(pressure, {})])
    metric("llm_metrics_macmon_up", "gauge", "Whether macmon gave a sample.", [(int(bool(readings)), {})])
    for series, _, description in MACMON_FIELDS:
        if series in readings:
            metric(series, "gauge", description, [(readings[series], {})])

    requests = [
        (count, {"client": client, "status": status})
        for client, statuses in sorted(state["requests"].items())
        for status, count in sorted(statuses.items())
    ]
    metric("llm_requests_total", "counter", "Generation requests.", requests)
    duration = "llm_request_duration_seconds"
    family(duration, "histogram", "Duration of generation requests.")
    total = 0
    for bound, count in zip([*map(str, BUCKETS), "+Inf"], state["buckets"]):
        total += count
        sample(duration + "_bucket", total, le=bound)
    sample(duration + "_sum", round(state["duration_sum"], 6))
    sample(duration + "_count", total)
    embeddings = [(count, {"client": client}) for client, count in sorted(state["embeddings"].items())]
    metric("llm_embedding_requests_total", "counter", "Embedding requests.", embeddings)
    tokens = [(state["tokens"][source], {"source": source}) for source in TOKEN_SOURCES]
    metric("llm_prompt_tokens_total", "counter", "Prompt tokens, from the cache or computed.", tokens)
    by_model("llm_model_starts_total", "counter", "Runner starts.", state["starts"])
    by_model("llm_model_last_load_seconds", "gauge", "Duration of the last load.", state["load_seconds"])
    by_model("llm_model_crash_restarts_total", "counter", "Reloads of a dead runner.", state["crashes"])
    metric(
        "llm_metrics_last_success_timestamp_seconds",
        "gauge",
        "Last pass that read the log and saved its state.",
        [(state["last_success"], {})],
    )
    return "\n".join(out) + "\n"


def run_pass(config, clock, fetch, run):
    """Read everything once, save the state and write the textfile; True when log and state worked."""
    state = load_state(config.state)
    previous_success = state["last_success"]
    ok = True
    try:
        lines = read_new_lines(state, config.log, config.max_bytes)
        names = read_client_names(config.client_names, config.owner_uid)
        for line in lines:
            count_line(state, line, names)
        state["last_success"] = int(clock())
    except OSError as error:
        log(f"Ollama's log unreadable ({type(error).__name__})")
        ok = False
    models = loaded_models(state, fetch)
    pressure = memory_pressure(run, config.sysctl)
    readings = macmon_readings(run, config.macmon)
    try:
        os.makedirs(os.path.dirname(config.state), exist_ok=True)
        write_atomically(config.state, json.dumps(state))
    except OSError as error:
        log(f"state not saved ({type(error).__name__})")
        state["last_success"] = previous_success
        ok = False
    write_atomically(config.output, render(state, models, pressure, readings))
    return ok


def run_command(argv, timeout):
    """A command's output; raises when it is missing, fails or takes too long."""
    return subprocess.run(argv, capture_output=True, check=True, text=True, timeout=timeout).stdout


def fetch_json(url):
    """GET a JSON document from loopback, never through a proxy."""
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(url, timeout=API_TIMEOUT_SECONDS) as response:
        return json.load(response)


def main(argv):
    """Command line of the launchd job (default.nix passes every path)."""
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("log", "state", "output", "client-names", "api-url", "macmon", "sysctl"):
        parser.add_argument("--" + option, required=True)
    config = parser.parse_args(argv)
    config.max_bytes = MAX_BYTES_PER_PASS
    config.owner_uid = 0
    try:
        ok = run_pass(config, time.time, lambda: fetch_json(config.api_url + "/api/ps"), run_command)
    except Exception as error:  # A traceback could quote data.
        log(f"pass failed ({type(error).__name__})")
        ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
