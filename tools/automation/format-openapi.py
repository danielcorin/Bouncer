#!/usr/bin/env python3
"""Keep API/openapi.yaml in one fixed form: JSON with 2-space indents, keys in their written order, non-ASCII kept.

That form is what `json.dumps(spec, indent=2, ensure_ascii=False) + "\\n"` writes, so a script can load the spec,
change it, and save it with a diff of only its own change. `scripts/generate-api.sh` runs `--write` before generating
(so a hand edit with stray indents comes out right), and its `--check` (the gate's `generated` step) runs `--check`.

The spec is OpenAPI 3.1 without the parts every operation would repeat. An operation says what it returns and what
its JSON body holds, and nothing else:

    "x-result": {"$ref": "#/components/schemas/Chat"}        the result's `data` (a binary string for a download)
    "x-body": {"properties": {...}, "required": [...]}       the body's fields; unknown fields are always refused
    "x-upload": true                                         the body is a file instead

`--expand <file>` writes the full OpenAPI document those stand for, for an HTTP server or any OpenAPI tool: each
operation's `responses` (200 with a `{requestId, data}` envelope named `<Operation>Result`, and the shared
`ErrorResult` for everything else) and its `requestBody` (a schema named `<Operation>Body`). `--schemas <file>`
writes the document with its schemas and no operations, which is what the Swift types are generated from while no
HTTP server is built (swift-openapi-generator refuses an operation without responses).
"""
import copy
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from macapp import ROOT  # noqa: E402

SPEC = ROOT / "API/openapi.yaml"
REF = "#/components/schemas/"
BINARY = {"type": "string", "format": "binary"}
ERROR_SCHEMAS = {
    "Error": {
        "type": "object",
        "properties": {"code": {"type": "string"}, "message": {"type": "string"},
                       "details": {"type": "object", "additionalProperties": {"type": "string"}}},
        "required": ["code", "message"],
        "additionalProperties": False,
    },
    "ErrorResult": {
        "type": "object",
        "properties": {"requestId": {"type": "string"}, "error": {"$ref": REF + "Error"}},
        "required": ["error"],
        "additionalProperties": False,
    },
}


def formatted(text):
    return json.dumps(json.loads(text), indent=2, ensure_ascii=False) + "\n"


def expand(document):
    """The full OpenAPI document a compact one stands for."""
    document = copy.deepcopy(document)
    schemas = document.setdefault("components", {}).setdefault("schemas", {})

    def add(name, schema):
        if name in schemas:
            sys.exit(f"{name} is a schema of its own and the name --expand gives an operation's envelope or body; rename the schema.")
        schemas[name] = schema

    for methods in document.get("paths", {}).values():
        for method, operation in methods.items():
            if not isinstance(operation, dict) or "operationId" not in operation:
                continue
            name = operation["operationId"][0].upper() + operation["operationId"][1:]
            full = {}
            for key, value in operation.items():
                if key == "x-result":
                    if value.get("format") == "binary":
                        completed = {"application/octet-stream": {"schema": BINARY}}
                    else:
                        add(name + "Result", {"type": "object", "properties": {"requestId": {"type": "string"}, "data": value},
                                              "required": ["requestId", "data"], "additionalProperties": False})
                        completed = {"application/json": {"schema": {"$ref": REF + name + "Result"}}}
                    full["responses"] = {
                        "200": {"description": "Operation completed", "content": completed},
                        "default": {"description": "Operation failed",
                                    "content": {"application/json": {"schema": {"$ref": REF + "ErrorResult"}}}},
                    }
                elif key == "x-body":
                    body = {"type": "object", "properties": value.get("properties", {})}
                    if "required" in value:
                        body["required"] = value["required"]
                    body["additionalProperties"] = False
                    add(name + "Body", body)
                    full["requestBody"] = {"required": True, "content": {"application/json": {"schema": {"$ref": REF + name + "Body"}}}}
                elif key == "x-upload":
                    if value:
                        full["requestBody"] = {"required": True, "content": {"application/octet-stream": {"schema": BINARY}}}
                else:
                    full[key] = value
            methods[method] = full
    for name, schema in ERROR_SCHEMAS.items():
        add(name, copy.deepcopy(schema))
    return document


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else "--write"
    text = SPEC.read_text()
    expected = formatted(text)
    if mode == "--write":
        if text != expected:
            SPEC.write_text(expected)
            print("Formatted API/openapi.yaml.", file=sys.stderr)
    elif mode == "--check":
        if text != expected:
            sys.exit("API/openapi.yaml isn't in its fixed form (2-space JSON). Run scripts/generate-api.sh, which formats it.")
    elif mode == "--expand" and len(sys.argv) == 3:
        Path(sys.argv[2]).write_text(json.dumps(expand(json.loads(text)), indent=2, ensure_ascii=False) + "\n")
    elif mode == "--schemas" and len(sys.argv) == 3:
        Path(sys.argv[2]).write_text(json.dumps({**json.loads(text), "paths": {}}, indent=2, ensure_ascii=False) + "\n")
    else:
        sys.exit("usage: format-openapi.py [--write|--check|--expand <file>|--schemas <file>]")
