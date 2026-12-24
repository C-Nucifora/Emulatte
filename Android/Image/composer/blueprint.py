"""Read Android.bp modules for one variant, without Soong.

This covers what the composer and its dependencies use: variables, `+`, select(), defaults and
the arch, target and product variable blocks that apply to an arm64 Android vendor module in a
userdebug build. Anything else in a file raises instead of being skipped.
"""

import json
import os
import re
import threading
from pathlib import Path

PLATFORM_SDK_VERSION = 37
# No product in this build sets the Soong config variables the dependencies read
# (aosp_mesa3d.perfetto, gfxstream.mesa3d_platforms, minigbm.platform), so each select falls
# through to its default.
SOONG_CONFIG = {}
RELEASE_FLAGS = {}
PRODUCT_VARIABLES = {"eng": False, "debuggable": True}
VARIANT_BLOCKS = (("arch", "arm64"), ("multilib", "lib64"), ("target", "linux"), ("target", "bionic"),
                  ("target", "android"), ("target", "android_arm64"),
                  ("target", "linux_bionic_or_android"), ("target", "not_windows"),
                  ("target", "vendor"), ("target", "vendor_or_product"))
EXPORTS = ("export_header_lib_headers", "export_static_lib_headers", "export_shared_lib_headers")

TOKEN = re.compile(r'''
    (?P<skip>\s+|//[^\n]*|/\*.*?\*/)
  | (?P<str>"(?:\\.|[^"\\])*")
  | (?P<raw>`[^`]*`)
  | (?P<num>-?\d+)
  | (?P<id>[A-Za-z_][A-Za-z0-9_.\-]*)
  | (?P<op>\+=|[{}\[\]():,=+@])
''', re.S | re.X)
UNSET = object()


def tokenize(text):
    tokens, position = [], 0
    while position < len(text):
        match = TOKEN.match(text, position)
        if not match:
            raise ValueError(f"unexpected text in Android.bp: {text[position:position + 30]!r}")
        position = match.end()
        kind, value = match.lastgroup, match.group(match.lastgroup)
        if kind == "skip":
            continue
        if kind == "str":
            value = json.loads(value)
        elif kind == "raw":
            kind, value = "str", value[1:-1]
        elif kind == "num":
            value = int(value)
        tokens.append((kind, value))
    return tokens + [("end", None)]


def add(a, b):
    if a is UNSET:
        return b
    if b is UNSET:
        return a
    if isinstance(a, dict) and isinstance(b, dict):
        return {**a, **{k: add(a[k], v) if k in a else v for k, v in b.items()}}
    return a + b


def merge(base, extra):
    """Append list properties and descend into maps, as Soong does for defaults and variants."""
    result = dict(base)
    for key, value in extra.items():
        if value is UNSET:
            continue
        old = result.get(key)
        if isinstance(old, list) and isinstance(value, list):
            result[key] = old + value
        elif isinstance(old, dict) and isinstance(value, dict):
            result[key] = merge(old, value)
        else:
            result[key] = value
    return result


class Parser:
    def __init__(self, text, variables):
        self.tokens = tokenize(text)
        self.position = 0
        self.variables = variables
        self.modules = []

    def peek(self):
        return self.tokens[self.position]

    def take(self, kind=None, value=None):
        token = self.tokens[self.position]
        if (kind and token[0] != kind) or (value is not None and token[1] != value):
            raise ValueError(f"expected {value or kind} in Android.bp, found {token[1]!r}")
        self.position += 1
        return token[1]

    def skip(self, value):
        if self.peek() == ("op", value):
            self.position += 1
            return True
        return False

    def file(self):
        while self.peek()[0] != "end":
            name = self.take("id")
            if self.skip("="):
                self.variables[name] = self.expression()
            elif self.skip("+="):
                self.variables[name] = add(self.variables[name], self.expression())
            else:
                self.modules.append((name, self.map()))

    def map(self):
        self.take("op", "{")
        result = {}
        while not self.skip("}"):
            key = self.take("id")
            self.take("op", ":")
            result[key] = self.expression()
            self.skip(",")
        return result

    def expression(self):
        value = self.term()
        while self.skip("+"):
            value = add(value, self.term())
        return value

    def term(self):
        kind, value = self.peek()
        if kind in ("str", "num"):
            return self.take()
        if (kind, value) == ("op", "["):
            self.take()
            items = []
            while not self.skip("]"):
                items.append(self.expression())
                self.skip(",")
            return items
        if (kind, value) == ("op", "{"):
            return self.map()
        name = self.take("id")
        if name in ("true", "false"):
            return name == "true"
        if name == "unset":
            return UNSET
        if name == "select":
            return self.select()
        return self.variables[name]

    def condition(self):
        function = self.take("id")
        self.take("op", "(")
        args = []
        while not self.skip(")"):
            args.append(self.take("str"))
            self.skip(",")
        if function == "os":
            return "android"
        if function == "arch":
            return "arm64"
        if function == "soong_config_variable":
            return SOONG_CONFIG.get(tuple(args))
        if function == "release_flag":
            return RELEASE_FLAGS.get(args[0])
        if function == "product_variable":
            return PRODUCT_VARIABLES.get(args[0])
        raise ValueError(f"unsupported select condition: {function}")

    def pattern(self):
        kind, value = self.peek()
        self.take()
        if kind == "id" and value in ("default", "any"):
            if self.skip("@"):
                self.take("id")
            return value
        return (value == "true",) if kind == "id" else (value,)

    def group(self, item):
        if not self.skip("("):
            return [item()]
        items = []
        while not self.skip(")"):
            items.append(item())
            self.skip(",")
        return items

    def select(self):
        self.take("op", "(")
        conditions = self.group(self.condition)
        self.take("op", ",")
        self.take("op", "{")
        result, found = UNSET, False
        while not self.skip("}"):
            patterns = self.group(self.pattern)
            self.take("op", ":")
            value = self.expression()
            self.skip(",")
            if found or len(patterns) != len(conditions):
                continue
            if all(p == "default" or c is not None and (p == "any" or p == (c,))
                   for p, c in zip(patterns, conditions)):
                result, found = value, True
        self.take("op", ")")
        return result


class Tree:
    """The Android.bp files below one directory, read on demand."""

    def __init__(self, root, prune=(), absent=()):
        """`prune` lists directories to skip. `absent` names defaults known to be outside the tree."""
        self.root = Path(root)
        self.prune = set(prune)
        self.absent = set(absent)
        self.parsed = {}
        self.index = None
        # Compile jobs on several threads read modules at once.
        self.lock = threading.RLock()

    def parse(self, path):
        with self.lock:
            return self.parse_locked(path)

    def parse_locked(self, path):
        if path not in self.parsed:
            variables = {}
            # Variables from the nearest Android.bp above are visible here.
            for parent in path.parent.relative_to(self.root).parents:
                above = self.root / parent / "Android.bp"
                if above.is_file():
                    variables.update(self.parse(above)[0])
                    break
            parser = Parser(path.read_text(errors="replace"), variables)
            parser.file()
            self.parsed[path] = (variables, parser.modules)
        return self.parsed[path]

    def files(self, name):
        with self.lock:
            if self.index is None:
                index = {}
                for folder, folders, files in os.walk(self.root, followlinks=True):
                    relative = os.path.relpath(folder, self.root)
                    # Sorted, so two modules with one name resolve alike on every host.
                    folders[:] = sorted(f for f in folders if f != ".git" and
                                        os.path.normpath(os.path.join(relative, f)) not in self.prune)
                    if "Android.bp" in files:
                        path = Path(folder, "Android.bp")
                        # Candidates only. raw() parses the file and checks the module's name.
                        for match in re.finditer(r'\bname:\s*"([^"]+)"', path.read_text(errors="replace")):
                            index.setdefault(match[1], []).append(path)
                self.index = index
            return self.index.get(name, [])

    def raw(self, name):
        # NDK stub declarations share the name of the real library. Prefer the real one.
        found = None
        for path in self.files(name):
            for kind, properties in self.parse(path)[1]:
                if properties.get("name") == name:
                    if not kind.startswith("ndk_"):
                        return kind, properties, path.parent
                    found = found or (kind, properties, path.parent)
        if not found:
            raise KeyError(name)
        return found

    def merged(self, name, seen=()):
        """Raw properties with those of the defaults in front, variant blocks still apart."""
        kind, properties, folder = self.raw(name)
        result = {}
        for default in properties.get("defaults", []):
            if default not in seen and default not in self.absent:
                inherited = self.merged(default, (*seen, name))[0]
                result = merge(result, {k: v for k, v in inherited.items() if k not in ("name", "defaults")})
        return merge(result, properties), kind, folder

    def module(self, name):
        """Properties for android, arm64 and vendor.

        Soong puts a module's general properties after those of its defaults, then appends
        the variant blocks of both. Link order depends on that. `_type` is the module type
        and `_dir` its directory below the root.
        """
        properties, kind, folder = self.merged(name)
        result = flatten(properties)
        result["_type"], result["_dir"] = kind, folder.relative_to(self.root).as_posix()
        return result

    def exported(self, name, seen=None):
        """Include entries a dependent gains from this module, in Soong's order.

        A plain entry is a directory below the root. ("system", dir) is passed with -isystem.
        ("generated", module) and ("missing", module) are for the caller to resolve.
        """
        seen = set() if seen is None else seen
        if name in seen:
            return []
        seen.add(name)
        if not self.files(name):
            return [("missing", name)]
        module = self.module(name)
        folder = module["_dir"]
        # LLNDK libraries show vendor code a different set of headers.
        llndk = module.get("llndk") if isinstance(module.get("llndk"), dict) else {}
        entries = [os.path.normpath(os.path.join(folder, d)) for d in
                   llndk.get("override_export_include_dirs", module.get("export_include_dirs", []))]
        entries += [("system", os.path.normpath(os.path.join(folder, d)))
                    for d in module.get("export_system_include_dirs", [])]
        if module["_type"] in ("aidl_interface", "hidl_interface"):
            entries.append(("generated", name))
        entries += [("generated", g) for g in module.get("export_generated_headers", [])]
        for key in (*EXPORTS, "whole_static_libs"):
            for dependency in module.get(key, []):
                entries += self.exported(dependency, seen)
        for dependency in llndk.get("export_llndk_headers", []):
            entries += self.exported(dependency, seen)
        return entries

    def includes(self, name):
        """Include entries the module's own sources compile with, after its local ones."""
        module = self.module(name)
        entries = [("generated", g) for g in module.get("generated_headers", [])]
        seen = set()
        for key in ("header_libs", "whole_static_libs", "static_libs", "shared_libs"):
            for dependency in module.get(key, []):
                entries += self.exported(dependency, seen)
        return list(dict.fromkeys(entries))


def flatten(properties):
    result = {k: v for k, v in properties.items()
              if k not in ("arch", "multilib", "target", "product_variables") and v is not UNSET}
    for outer, inner in VARIANT_BLOCKS:
        block = properties.get(outer, {})
        if isinstance(block, dict) and isinstance(block.get(inner), dict):
            result = merge(result, block[inner])
    variables = properties.get("product_variables", {})
    if isinstance(variables, dict):
        sdk = variables.get("platform_sdk_version")
        if isinstance(sdk, dict):
            result = merge(result, {k: [item.replace("%d", str(PLATFORM_SDK_VERSION)) for item in v]
                                    for k, v in sdk.items() if isinstance(v, list)})
        if PRODUCT_VARIABLES["debuggable"] and isinstance(variables.get("debuggable"), dict):
            result = merge(result, variables["debuggable"])
    return result
