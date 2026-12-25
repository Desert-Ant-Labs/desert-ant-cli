#!/usr/bin/env python3
"""Zero-dependency conformance validator for docs/integration/ schemas and fixtures.

Runs directly (`python3 docs/integration/validate.py`) and from `Tools/check`.
"""

import json
import os
import re
import sys
from datetime import datetime

ROOT = os.path.dirname(os.path.abspath(__file__))
SCHEMAS_DIR = os.path.join(ROOT, "schemas")
FIXTURES_DIR = os.path.join(ROOT, "fixtures")

ISO_RE = re.compile(
    r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$"
)


def resolve_ref(root_schema, ref):
    if not ref.startswith("#/"):
        raise ValueError(f"Only local refs supported, got {ref}")
    node = root_schema
    for part in ref[2:].split("/"):
        node = node[part]
    return node


def check_type(val, expected):
    if isinstance(expected, list):
        return any(check_type(val, t) for t in expected)
    if expected == "null":
        return val is None
    if expected == "boolean":
        return isinstance(val, bool)
    if expected == "integer":
        return isinstance(val, int) and not isinstance(val, bool)
    if expected == "number":
        return isinstance(val, (int, float)) and not isinstance(val, bool)
    if expected == "string":
        return isinstance(val, str)
    if expected == "array":
        return isinstance(val, list)
    if expected == "object":
        return isinstance(val, dict)
    return True


def strict_equal(a, b):
    return type(a) is type(b) and a == b


def validate(value, schema, root_schema=None, path="$"):
    if root_schema is None:
        root_schema = schema
    errors = []

    if "$ref" in schema:
        target = resolve_ref(root_schema, schema["$ref"])
        return validate(value, target, root_schema, path)

    if "not" in schema:
        if not validate(value, schema["not"], root_schema, path):
            errors.append(f"{path}: matched forbidden 'not' subschema")

    if "oneOf" in schema:
        matches = 0
        for sub in schema["oneOf"]:
            if not validate(value, sub, root_schema, path):
                matches += 1
        if matches != 1:
            errors.append(f"{path}: expected exactly 1 oneOf match, got {matches}")
        return errors

    if "const" in schema:
        if not strict_equal(value, schema["const"]):
            errors.append(f"{path}: expected const {schema['const']!r}, got {value!r}")
            return errors

    if "enum" in schema:
        if not any(strict_equal(value, item) for item in schema["enum"]):
            errors.append(f"{path}: value {value!r} not in enum {schema['enum']!r}")
            return errors

    if "type" in schema and not check_type(value, schema["type"]):
        errors.append(
            f"{path}: expected type {schema['type']!r}, got {type(value).__name__}"
        )
        return errors

    if isinstance(value, str):
        if "minLength" in schema and len(value) < schema["minLength"]:
            errors.append(f"{path}: length {len(value)} < minLength {schema['minLength']}")
        if "pattern" in schema and not re.search(schema["pattern"], value):
            errors.append(f"{path}: {value!r} does not match pattern {schema['pattern']!r}")
        if schema.get("format") == "date-time":
            if not ISO_RE.match(value):
                errors.append(f"{path}: invalid date-time {value!r}")
            else:
                try:
                    datetime.fromisoformat(value.replace("Z", "+00:00"))
                except ValueError:
                    errors.append(f"{path}: unparseable date-time {value!r}")

    if isinstance(value, (int, float)) and not isinstance(value, bool):
        if "minimum" in schema and value < schema["minimum"]:
            errors.append(f"{path}: {value} < minimum {schema['minimum']}")
        if "maximum" in schema and value > schema["maximum"]:
            errors.append(f"{path}: {value} > maximum {schema['maximum']}")

    if isinstance(value, list):
        if schema.get("uniqueItems"):
            seen = []
            for item in value:
                if any(strict_equal(item, prev) for prev in seen):
                    errors.append(f"{path}: duplicate item {item!r}")
                seen.append(item)
        if "items" in schema:
            for idx, item in enumerate(value):
                errors.extend(validate(item, schema["items"], root_schema, f"{path}[{idx}]"))

    if isinstance(value, dict):
        for req in schema.get("required", []):
            if req not in value:
                errors.append(f"{path}: missing required field {req!r}")
        props = schema.get("properties", {})
        for k, v in value.items():
            if k in props:
                errors.extend(validate(v, props[k], root_schema, f"{path}.{k}"))
            elif schema.get("additionalProperties") is False:
                errors.append(f"{path}: unexpected field {k!r}")

    return errors


def check_invariants(doc, name):
    errors = []
    if isinstance(doc, dict):
        caps = doc.get("capabilities")
        if isinstance(caps, list) and caps != sorted(caps):
            errors.append(f"{name}.capabilities: must be sorted ({caps!r})")
        locks = doc.get("locks")
        if isinstance(locks, list):
            for idx, entry in enumerate(locks):
                if isinstance(entry, dict):
                    s = entry.get("startLine")
                    e = entry.get("endLine")
                    if isinstance(s, int) and isinstance(e, int) and e < s:
                        errors.append(f"{name}.locks[{idx}]: endLine ({e}) < startLine ({s})")
        edit = doc.get("edit")
        if isinstance(edit, dict):
            s = edit.get("startLine")
            e = edit.get("endLine")
            if isinstance(s, int) and isinstance(e, int) and e < s:
                errors.append(f"{name}.edit: endLine ({e}) < startLine ({s})")
    return errors


def load_json(path):
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)


def parse_skill_markdown(text):
    lines = text.replace("\r\n", "\n").split("\n")
    meta = {}
    body_start = 0
    if lines and lines[0].strip() == "---":
        for i in range(1, len(lines)):
            if lines[i].strip() == "---":
                body_start = i + 1
                break
            if ":" in lines[i]:
                k, v = lines[i].split(":", 1)
                v = v.strip()
                if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
                    v = v[1:-1]
                meta[k.strip().lower()] = v
    body = "\n".join(lines[body_start:]).strip()
    return meta, body


def run_negative_self_tests(schemas):
    errors = []
    # 1. Invalid workspaceKind must be rejected.
    bad_status = dict(schemas["status.schema.json"]["examples"][0])
    bad_status["workspaceKind"] = "obsidian"
    if not validate(bad_status, schemas["status.schema.json"]):
        errors.append("self-test: status.schema.json accepted invalid workspaceKind 'obsidian'")

    # 2. Skill preferredMode='auto-edit' and digit-prefixed skill name must be rejected.
    bad_skill = dict(schemas["skill.schema.json"]["examples"][0])
    bad_skill["preferredMode"] = "auto-edit"
    if not validate(bad_skill, schemas["skill.schema.json"]):
        errors.append("self-test: skill.schema.json accepted preferredMode 'auto-edit'")
    bad_skill2 = dict(schemas["skill.schema.json"]["examples"][0])
    bad_skill2["name"] = "1-draft"
    if not validate(bad_skill2, schemas["skill.schema.json"]):
        errors.append("self-test: skill.schema.json accepted digit-prefixed name '1-draft'")

    # 3. Project permissions containing global-only alwaysAllowWeb must be rejected.
    bad_perms = dict(schemas["permissions.schema.json"]["examples"][0])
    bad_perms["alwaysAllowWeb"] = True
    if not validate(bad_perms, schemas["permissions.schema.json"]):
        errors.append("self-test: permissions.schema.json accepted alwaysAllowWeb")

    # 4. endLine < startLine invariant check must fail.
    bad_locks = {"schemaVersion": 1, "locks": [{"startLine": 10, "endLine": 5}]}
    if not check_invariants(bad_locks, "bad_locks"):
        errors.append("self-test: check_invariants failed to catch endLine < startLine")

    return errors


def main():
    failures = []

    schema_files = sorted(f for f in os.listdir(SCHEMAS_DIR) if f.endswith(".schema.json"))
    schemas = {}
    for sf in schema_files:
        full = os.path.join(SCHEMAS_DIR, sf)
        s = load_json(full)
        schemas[sf] = s
        for idx, ex in enumerate(s.get("examples", [])):
            failures.extend(validate(ex, s, s, f"{sf}#examples[{idx}]"))
            failures.extend(check_invariants(ex, f"{sf}#examples[{idx}]"))
            if isinstance(ex, dict):
                with_extra = dict(ex)
                with_extra["xClientMeta"] = {"preserved": True}
                failures.extend(validate(with_extra, s, s, f"{sf}#examples[{idx}]+extra"))

    fixture_pairs = [
        ("paths.json", "paths.schema.json"),
        ("commands.json", "commands.schema.json"),
        ("status.json", "status.schema.json"),
        ("locks.json", "locks.schema.json"),
        ("permissions.json", "permissions.schema.json"),
        ("permissions-global.json", "permissions-global.schema.json"),
        ("history-index.json", "history-index.schema.json"),
        ("skill.parsed.json", "skill.schema.json"),
        ("server.json", "server.schema.json"),
        ("document-extension.json", "document-extension.schema.json"),
    ]

    for fx_name, sc_name in fixture_pairs:
        fx = load_json(os.path.join(FIXTURES_DIR, fx_name))
        sc = schemas[sc_name]
        failures.extend(validate(fx, sc, sc, fx_name))
        failures.extend(check_invariants(fx, fx_name))

    tr_schema = schemas["transcript.schema.json"]
    with open(os.path.join(FIXTURES_DIR, "transcript.jsonl"), "r", encoding="utf-8") as f:
        for line_no, raw in enumerate(f, 1):
            line = raw.strip()
            if not line:
                continue
            rec = json.loads(line)
            failures.extend(validate(rec, tr_schema, tr_schema, f"transcript.jsonl:{line_no}"))
            failures.extend(check_invariants(rec, f"transcript.jsonl:{line_no}"))

    with open(os.path.join(FIXTURES_DIR, "skill.md"), "r", encoding="utf-8") as f:
        meta, body = parse_skill_markdown(f.read())
    parsed_fx = load_json(os.path.join(FIXTURES_DIR, "skill.parsed.json"))
    if meta.get("description") != parsed_fx.get("description"):
        failures.append("skill.md description does not match skill.parsed.json")
    if meta.get("category") != parsed_fx.get("category"):
        failures.append("skill.md category does not match skill.parsed.json")
    if meta.get("mode") != parsed_fx.get("preferredMode"):
        failures.append("skill.md mode does not match skill.parsed.json")
    if meta.get("arguments") != parsed_fx.get("argumentsHint"):
        failures.append("skill.md arguments does not match skill.parsed.json")
    if body != parsed_fx.get("promptTemplate"):
        failures.append("skill.md body does not match skill.parsed.json promptTemplate")

    failures.extend(run_negative_self_tests(schemas))

    if failures:
        for err in failures:
            print(f"FAIL: {err}", file=sys.stderr)
        sys.exit(1)

    print(
        f"Integration conformance OK: {len(schemas)} schemas, "
        f"{len(fixture_pairs) + 2} fixtures, and negative self-tests validated."
    )


if __name__ == "__main__":
    main()
