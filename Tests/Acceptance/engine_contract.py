"""The engine's line protocol. See Tools/Engine/README.md for the notation."""

import json
from pathlib import Path
import re


ROOT = Path(__file__).resolve().parents[2]


def unique_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"repeated key in engine contract: {key}")
        result[key] = value
    return result


CONTRACT = json.loads((ROOT / "Tools/Engine/contract.json").read_text(encoding="utf-8"),
                      object_pairs_hook=unique_keys)
ENGINES = CONTRACT["engineStages"]
UPDATE_ONLY = {"--revert", "--if-unstarted", "--copy"}


def without_comments(source):
    """Keep quoted strings, including URLs."""
    return re.sub(r'("(?:\\.|[^"\\\n])*")|//[^\n]*|/\*.*?\*/',
                  lambda match: match.group(1) or " ", source, flags=re.S)


def quoted(source):
    return re.findall(r'"([^"\n]*)"', source)
