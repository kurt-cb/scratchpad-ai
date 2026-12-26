"""The contract's schemas and their examples.

Each example in schema/examples/ is named for the definition it is (`<definition>.<what>.json`) and
must be one, by its schema and by the rules a schema can't say. Each one in schema/not-valid/ must
be refused.

References: docs/DESIGN.md
"""
from __future__ import annotations

import base64
import binascii
import json
import re
from pathlib import Path

import pytest
from jsonschema import Draft202012Validator
from referencing import Registry, Resource

SCHEMA = Path(__file__).resolve().parents[1]
REPO = SCHEMA.parent

SCHEMAS = {name: json.loads((SCHEMA / f"{name}.schema.json").read_text())
           for name in ("profile", "pairing", "channel", "features")}
REGISTRY = Registry().with_resources(
    (s["$id"], Resource.from_contents(s)) for s in SCHEMAS.values())

WHERE = {"profile": "profile"}
for _name in ("pairing", "channel", "features"):
    WHERE.update({d: _name for d in SCHEMAS[_name]["$defs"]})

BODIES = {"profile", "pair_request", "pair_answer", "me_answer", "profile_answer", "refusal",
          "poll_answer", "events_post", "screenshot_data", "play_data", "capture_data",
          "talk_answer", "blocked_post", "update_answer", "addresses_answer", "settings_values", "setting_change"}


def validator(definition: str) -> Draft202012Validator:
    schema = SCHEMAS[WHERE[definition]]
    ref = schema["$id"] if definition == "profile" else f"{schema['$id']}#/$defs/{definition}"
    return Draft202012Validator({"$ref": ref}, registry=REGISTRY)


def profile_problems(p: dict) -> list[str]:
    """What a profile breaks that its schema can't say."""
    out = []
    buttons = [b for b in p.get("buttons", []) if isinstance(b, dict)]
    ids = [b.get("id") for b in buttons]
    if len(ids) != len(set(ids)):
        out.append("two buttons share an id")
    if sum(1 for b in buttons if b.get("keep") == "under") > 1:
        out.append("more than one button is under")
    if sum(1 for b in buttons if b.get("start")) > 1:
        out.append("more than one button starts")
    if not any(b.get("kind") == "page" for b in buttons):
        out.append("no button shows a page")
    if any(b.get("kind") == "talk" for b in buttons) and "talk" not in p.get("features", {}):
        out.append("a talk button with no talk feature")
    settings = p.get("settings", {})
    items = settings.get("items", []) if isinstance(settings, dict) else []
    for s in items:
        if (isinstance(s, dict) and s.get("kind") == "number"
                and all(isinstance(s.get(k), (int, float)) for k in ("min", "max"))
                and not s["max"] > s["min"]):
            out.append("a number setting's max isn't more than its min")
    return out


def problems(definition: str, doc: dict) -> list[str]:
    """The rules beyond the schema, for the definitions that have any."""
    if definition == "profile":
        return profile_problems(doc)
    if definition in ("pair_answer", "profile_answer"):
        return profile_problems(doc.get("profile", {}))
    if definition == "poll_answer":
        out = []
        commands = [c for c in doc.get("commands", []) if isinstance(c, dict)]
        seqs = [c.get("seq", 0) for c in commands]
        if any(b <= a for a, b in zip(seqs, seqs[1:])):
            out.append("the commands' seq doesn't rise")
        if seqs and seqs[-1] != doc.get("seq"):
            out.append("seq isn't the last command's")
        ids = [c.get("id") for c in commands]
        if len(ids) != len(set(ids)):
            out.append("two commands share an id")
        return out
    if definition == "screenshot_data":
        try:
            raw = base64.b64decode(doc["image"], validate=True)
        except (binascii.Error, ValueError):
            return ["the image isn't base64"]
        return [] if raw[:3] == b"\xff\xd8\xff" else ["the image isn't a JPEG"]
    return []


def examples(folder: str) -> list[Path]:
    return sorted((SCHEMA / folder).glob("*.json"))


def definition_of(path: Path) -> str:
    return path.name.split(".", 1)[0]


@pytest.mark.parametrize("name", sorted(SCHEMAS))
def test_each_schema_is_a_2020_12_schema(name):
    Draft202012Validator.check_schema(SCHEMAS[name])


@pytest.mark.parametrize("path", examples("examples"), ids=lambda p: p.name)
def test_each_example_is_valid(path):
    doc = json.loads(path.read_text())
    errors = [e.message for e in validator(definition_of(path)).iter_errors(doc)]
    assert errors == [], f"{path.name}: {errors}"
    assert problems(definition_of(path), doc) == []


@pytest.mark.parametrize("path", examples("not-valid"), ids=lambda p: p.name)
def test_each_not_valid_example_is_refused(path):
    doc = json.loads(path.read_text())
    definition = definition_of(path)
    refused = not validator(definition).is_valid(doc) or bool(problems(definition, doc))
    assert refused, f"{path.name} should be refused, and is taken"


@pytest.mark.parametrize("path", [p for p in examples("not-valid")
                                  if definition_of(p) in ("profile", "poll_answer")],
                         ids=lambda p: p.name)
def test_a_rule_breaking_example_breaks_only_that_rule(path):
    """One the schema takes is refused by a rule beyond it, so each rule is shown to work."""
    doc = json.loads(path.read_text())
    definition = definition_of(path)
    if validator(definition).is_valid(doc):
        assert len(problems(definition, doc)) == 1, path.name


@pytest.mark.parametrize("count, taken", [(16, True), (17, False)])
def test_the_device_cookie_goes_to_at_most_16_paths(count, taken):
    doc = json.loads((SCHEMA / "examples" / "profile.minimal.json").read_text())
    doc["features"] = {"device_cookie": {"name": "device",
                                         "paths": [f"/p{i}/" for i in range(count)]}}
    assert validator("profile").is_valid(doc) is taken


def test_every_example_names_a_definition():
    for path in examples("examples") + examples("not-valid"):
        assert definition_of(path) in WHERE, f"{path.name}: no definition {definition_of(path)!r}"


def test_each_body_has_an_example():
    assert BODIES - {definition_of(p) for p in examples("examples")} == set()


def test_the_examples_carry_no_real_token():
    for path in examples("examples") + examples("not-valid"):
        for token in re.findall(r'"token":\s*"([^"]*)"', path.read_text()):
            assert token.startswith("EXAMPLE-"), f"{path.name} carries a token that isn't an example's"


def test_the_examples_name_only_made_up_hosts():
    """Every host named in an example is a reserved example name, never a real server's."""
    for path in examples("examples") + examples("not-valid"):
        for found in re.findall(r"https?://([^/\"\s:]+)", path.read_text()):
            host = found.rstrip(".")
            assert re.fullmatch(r"(?:[a-z0-9-]+\.)*example\.(?:org|com|net)", host), \
                f"{path.name} names {host}"


def test_a_command_the_schema_lists_has_its_arguments_checked():
    commands = SCHEMAS["channel"]["$defs"]["command"]
    listed = set(commands["properties"]["cmd"]["enum"])
    checked = set()
    for rule in commands["allOf"]:
        cmd = rule["if"]["properties"]["cmd"]
        checked |= {cmd["const"]} if "const" in cmd else set(cmd["enum"])
    assert listed == checked


def test_the_design_names_every_command_and_event():
    design = (REPO / "docs/DESIGN.md").read_text()
    channel = SCHEMAS["channel"]["$defs"]
    for cmd in channel["command"]["properties"]["cmd"]["enum"]:
        assert f"`{cmd}`" in design, f"the design doesn't name the command {cmd}"
    for event in channel["event"]["properties"]["event"]["enum"]:
        assert f"`{event}`" in design, f"the design doesn't name the event {event}"
    for feature in SCHEMAS["profile"]["$defs"]["features"]["properties"]:
        assert f"`{feature}`" in design, f"the design doesn't name the feature {feature}"
