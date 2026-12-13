#!/usr/bin/env python3
"""Contract failures must be diagnosed before invalid Swift is emitted."""
import copy
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from macapp import PACKAGE, ROOT, TOOLS, generation  # noqa: E402

GENERATOR = PACKAGE / ".build/debug/app-interface"
SPEC = json.loads((ROOT / "API/openapi.yaml").read_text())


def operations(document):
    return [op for item in document["paths"].values() for op in item.values() if isinstance(op, dict) and "operationId" in op]


def reject(change, expected):
    document = copy.deepcopy(SPEC)
    change(document)
    with tempfile.TemporaryDirectory() as temporary:
        path = Path(temporary) / "openapi.json"
        path.write_text(json.dumps(document))
        # The generator reads generation.json beside the spec (the CLI's name).
        shutil.copy(ROOT / "API/generation.json", Path(temporary) / "generation.json")
        result = subprocess.run([str(GENERATOR), str(path), str(Path(temporary) / "generated"), "TestCore"], capture_output=True, text=True)
        assert result.returncode != 0, "Generator accepted invalid contract"
        assert expected in result.stderr, result.stderr
        assert not (Path(temporary) / "generated").exists(), "Invalid contract wrote partial output"


reject(lambda d: operations(d)[1].update(operationId=operations(d)[0]["operationId"]), "Duplicate operation IDs")
reject(lambda d: operations(d)[1]["x-cli"].update(command=operations(d)[0]["x-cli"]["command"]), "Duplicate CLI commands")
reject(lambda d: operations(d)[0]["x-cli"].update(renderer="renderStatus"), "custom behavior belongs in Swift")
reject(lambda d: operations(d)[0].update(operationId="class"), "Reserved Swift operation ID")
reject(lambda d: d["paths"]["/v1/configuration/{key}"]["put"]["x-cli"]["bindings"]["body.value"].update(option="--json"), "reserved option")
reject(lambda d: d["paths"]["/v1/configuration/{key}"]["put"]["x-cli"]["bindings"]["path.key"].update(argument=2), "positional arguments must be contiguous")
reject(lambda d: d["paths"]["/v1/configuration/{key}"]["put"]["x-cli"]["bindings"].update({"body.missing": {"option": "--missing"}}), "unknown CLI field binding")
if "x-cli-groups" in SPEC:
    group = sorted(SPEC["x-cli-groups"])[0]
    reject(lambda d: d["x-cli-groups"].pop(group), f"needs a description for command group {group}")
    reject(lambda d: d["x-cli-groups"].update({"not-a-group": "Not a command group"}), "describes unknown command group not-a-group")
# A field without a description would print only its name and type in --help.
reject(lambda d: [p.pop("description") for op in operations(d) for p in op.get("parameters", []) if p["name"] == "key"], "add a description")
reject(lambda d: d["paths"]["/v1/configuration/{key}"]["put"]["x-body"]["properties"]["value"].update(type="object"), "unsupported input schema")
# The spec says x-body and x-result; the HTTP wrapping they stand for is written by `format-openapi.py --expand`.
reject(lambda d: operations(d)[0].pop("x-result"), "x-result is required")
reject(lambda d: operations(d)[0].update(responses={"200": {"description": "Operation completed"}}), "responses are written by --expand")
reject(lambda d: d["paths"]["/v1/configuration/{key}"]["put"]["x-body"].update(additionalProperties=True), "x-body takes properties and required")

# The full document `--expand` writes is one an OpenAPI generator accepts, with an envelope for every operation and a
# body schema for every operation that has body fields. That keeps an HTTP server an option without the spec
# carrying its wrapping.
formatter = importlib.util.spec_from_file_location("format_openapi", TOOLS / "format-openapi.py")
format_openapi = importlib.util.module_from_spec(formatter)
formatter.loader.exec_module(format_openapi)
expanded = format_openapi.expand(SPEC)
schemas = expanded["components"]["schemas"]
for operation in operations(expanded):
    name = operation["operationId"][0].upper() + operation["operationId"][1:]
    assert "x-result" not in operation and "x-body" not in operation, name
    completed = operation["responses"]["200"]["content"]
    if "application/octet-stream" in completed:  # a download answers with the file itself, without an envelope
        assert name + "Result" not in schemas, name
    else:
        assert completed["application/json"]["schema"] == {"$ref": f"#/components/schemas/{name}Result"}, name
        assert set(schemas[name + "Result"]["properties"]) == {"requestId", "data"}, name
    assert operation["responses"]["default"]["content"]["application/json"]["schema"] == {"$ref": "#/components/schemas/ErrorResult"}, name
    if "application/json" in operation.get("requestBody", {}).get("content", {}):  # an upload's body is the file
        assert schemas[name + "Body"]["additionalProperties"] is False, name

# Everything a client decodes is generated open, so a result gaining a field doesn't break an older client: no
# `additionalProperties: false` outside the bodies, in either document the Swift types come from.
def closed(value):
    if isinstance(value, dict):
        return value.get("additionalProperties") is False or any(closed(item) for item in value.values())
    return isinstance(value, list) and any(closed(item) for item in value)


body_names = {operation["operationId"][0].upper() + operation["operationId"][1:] + "Body"
              for operation in operations(SPEC) if "x-body" in operation}
for name, schema in schemas.items():
    assert name in body_names or not closed(schema), f"{name} is generated closed; an older client would refuse a new field"
assert not closed(format_openapi.schemas_only(SPEC)["components"]["schemas"]), "--schemas left a schema closed"
bodies = sum("x-body" in operation for operation in operations(SPEC))
uploads = sum(operation.get("x-upload") is True for operation in operations(SPEC))
assert sum("requestBody" in operation for operation in operations(expanded)) == bodies + uploads and bodies > 0
downloads = sum(operation["x-result"].get("format") == "binary" for operation in operations(SPEC))
assert len(schemas) == len(SPEC["components"]["schemas"]) + len(operations(SPEC)) - downloads + bodies + 2, "Envelopes, bodies, Error, and ErrorResult"
with tempfile.TemporaryDirectory() as temporary:
    document = Path(temporary) / "openapi.json"
    document.write_text(json.dumps(expanded))
    result = subprocess.run([str(GENERATOR.with_name("swift-openapi-generator")), "generate", str(document), "--mode", "types", "--mode", "server",
                             "--output-directory", str(Path(temporary) / "generated")], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr[-2000:]
    assert (Path(temporary) / "generated/Server.swift").exists(), "The expanded document generates an HTTP server"

# Only code with a caller is generated: with HTTP off, the committed sources carry the schemas (APIData) and the
# automation catalog, but no HTTP request/response types and no server bridge.
generated = ROOT / "Sources/Shared/API/Generated"
types = sorted(p.name for p in generated.glob("Types*.swift"))
if generation().get("http"):
    assert "Types+Operations.swift" in types and (ROOT / "Sources/HTTP/Generated").is_dir(), "HTTP on but its sources are missing"
else:
    assert types == ["Types+Components+Schemas.swift", "Types+Components.swift"], f"HTTP off but generated {types}"
    assert not (ROOT / "Sources/HTTP/Generated").exists(), "HTTP off but a server bridge was generated"
print("Generator contract rejection, expansion, and generated-set tests passed.")
