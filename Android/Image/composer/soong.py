"""Compile, link and strip one vendor binary the way Soong does, without Soong.

The variant is fixed: Android arm64 armv8-a cortex-a53, vendor, inside an APEX, ThinLTO,
release configuration cp4a. Flag lists and their order follow build/soong at dd2b84ae:
cc/config/global.go, cc/config/arm64_device.go, cc/compiler.go, cc/linker.go, cc/binary.go,
cc/library.go, cc/object.go, cc/lto.go, cc/stl.go, cc/cc.go, rust/config/global.go,
rust/compiler.go, rust/library.go and rust/builder.go.

Every command runs in the build tree with relative paths, so the output does not depend on
where the tree is.
"""

import os
import re
import shlex
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import blueprint

CLANG = "prebuilts/clang/host/linux-x86/clang-r596125"
RUST = "prebuilts/rust-toolchain/linux-x86"
RUST_VERSION = "1.96.0"
TOOLS = "prebuilts/build-tools/linux-x86/bin"
OUT = "out"
TRIPLE = "aarch64-linux-android"
SDK = "37"
VENDOR_API = "202604"

COMMON_GLOBAL_CFLAGS = """
-O2 -Wall -Wextra -Wpointer-arith -Wunguarded-availability -Werror=bool-operation
-Werror=date-time -Werror=format-security -Werror=int-conversion -Werror=multichar
-Werror=pragma-pack -Werror=pragma-pack-suspicious-include -Werror=sizeof-array-div
-Werror=sizeof-pointer-memaccess -Werror=string-plus-int -Werror=unreachable-code-loop-increment
-Wno-error=deprecated-declarations -Wno-c23-extensions -Wno-c99-designator
-Wno-gnu-folding-constant -Wno-inconsistent-missing-override -Wno-error=reorder-init-list
-Wno-reorder-init-list -Wno-sign-compare -Wno-unused -DANDROID -DNDEBUG -UDEBUG
-D__compiler_offsetof=__builtin_offsetof -D__ANDROID_UNAVAILABLE_SYMBOLS_ARE_WEAK__ -faddrsig
-fdebug-default-version=5 -fcolor-diagnostics -ffp-contract=off -fno-exceptions
-fno-strict-aliasing -fmessage-length=0 -gsimple-template-names -gz=zstd -no-canonical-prefixes
-fdebug-prefix-map=/proc/self/cwd= -ftrivial-auto-var-init=zero -g""".split()
DEVICE_GLOBAL_CFLAGS = """
-ffunction-sections -fdata-sections -fno-short-enums -funwind-tables -Wa,--noexecstack
-D_FORTIFY_SOURCE=3 -fstack-protector-strong -Werror=non-virtual-dtor -Werror=address
-Werror=sequence-point""".split()
# TARGET_NO_BIONIC_PAGE_SIZE_MACRO is true once the vendor API level reaches 35.
ARM64_CFLAGS = ["-Werror=implicit-function-declaration", "-fstack-clash-protection",
                "-D__BIONIC_NO_PAGE_SIZE_MACRO"]
ARCH_CFLAGS = ["-march=armv8-a", "-mcpu=cortex-a53"]
EXTERNAL_CFLAGS = """
-Wno-enum-compare -Wno-enum-compare-switch -Wno-null-pointer-arithmetic
-Wno-null-pointer-subtraction -Wno-string-concatenation -Wno-deprecated-non-prototype
-Wno-unused -Wno-unused-but-set-variable -Wno-deprecated
-Wno-tautological-constant-compare""".split()
GLOBAL_CPPFLAGS = ["-Wimplicit-fallthrough", "-D_LIBCPP_ENABLE_THREAD_SAFETY_ANNOTATIONS",
                   "-Wno-gnu-include-next", "-fvisibility-inlines-hidden"]
GLOBAL_ASFLAGS = ["-D__ASSEMBLY__", "-fdebug-default-version=4"]
NO_OVERRIDE_CFLAGS = """
-Werror=address-of-temporary -Werror=dangling -Werror=format-insufficient-args
-Werror=fortify-source -Werror=incompatible-function-pointer-types -Werror=int-in-bool-context
-Werror=int-to-pointer-cast -Werror=null-dereference -Werror=return-type -Werror=xor-used-as-pow
-Wno-missing-field-initializers -Wno-packed-non-pod -Wno-error=tautological-constant-compare
-Wno-implicit-int-float-conversion -Wno-tautological-overlap-compare -Wno-deprecated-copy
-Wno-zero-as-null-pointer-constant -Wno-deprecated-anon-enum-enum-conversion
-Wno-deprecated-enum-enum-conversion -Wno-error=pessimizing-move -Wno-non-c-typedef-for-linkage
-Wno-align-mismatch -Wno-error=unused-but-set-parameter -Wno-error=deprecated
-Wno-error=invalid-offsetof -Wno-error=nontrivial-memcall -Wno-invalid-specialization
-Wno-unterminated-string-initialization -Wno-implicit-int-conversion-on-negation
-Wno-default-const-init-field-unsafe -Wno-default-const-init-var-unsafe
-Wno-preferred-type-bitfield-enum-conversion -Wno-implicit-enum-enum-cast
-Wno-character-conversion -Wno-error=uninitialized-const-pointer
-Wno-incompatible-pointer-types -Wno-c2y-extensions -Wno-vla-cxx-extension
-Wno-cast-function-type-mismatch""".split()
# cp4a leaves RELEASE_USE_FNO_COMMON_FOR_3P_CODE unset, so third-party code gets -fcommon.
NO_OVERRIDE_EXTERNAL_CFLAGS = """
-Wno-format-insufficient-args -Wno-misleading-indentation -Wno-unused -Wno-unused-parameter
-Wno-unused-but-set-parameter -Wno-unused-variable -Wno-unqualified-std-cast-call
-Wno-array-parameter -Wno-gnu-offsetof-extensions -Wno-pessimizing-move
-Wno-pointer-to-int-cast -fcommon""".split()
LTO_CFLAGS = ["-flto=thin", "-fsplit-lto-unit"]
STUB_CFLAGS = """
-Wno-incompatible-library-redeclaration -Wno-incomplete-setjmp-declaration
-Wno-builtin-requires-header -Wno-invalid-noreturn -Wall -Werror -fno-unwind-tables""".split()
DEVICE_LDFLAGS = """
-Wl,-z,noexecstack -Wl,-z,relro -Wl,-z,now -Wl,--build-id=md5 -Wl,--fatal-warnings
-Wl,--no-undefined-version -Wl,--exclude-libs,libunwind_llvm.a -Wl,--exclude-libs,libunwind.a
-Wl,--compress-debug-sections=zstd -fuse-ld=lld -Wl,--icf=safe -Wl,--no-demangle""".split()
# PRODUCT_MAX_PAGE_SIZE_SUPPORTED is 16384 for the Cuttlefish phone.
ARM64_LDFLAGS = ["-Wl,-z,separate-code", "-Wl,-z,separate-loadable-segments",
                 "-Wl,-z,max-page-size=16384"]

BIONIC_INCLUDES = ["bionic/libc/include", "bionic/libc/kernel/uapi", "bionic/libc/kernel/android/scsi",
                   "bionic/libc/kernel/android/uapi", "bionic/libc/kernel/uapi/asm-arm64"]
LIBCXX_INCLUDES = [f"{CLANG}/android_libc++/platform/aarch64/include/c++/v1", f"{CLANG}/include/c++/v1"]
PREBUILT_STATIC = {"libc++demangle": f"{CLANG}/android_libc++/platform/aarch64/lib/libc++demangle.a"}
BUILTINS = f"{CLANG}/lib/clang/22/lib/linux/libclang_rt.builtins-aarch64-android.a"
SYSTEM_SHARED = ["libc++", "libc", "libm", "libdl"]

# Libraries whose headers nothing compiled here includes. Their projects are not fetched.
UNUSED_HEADERS = {"libaudio_system_headers", "jni_headers", "blake3", "libperfetto_client_experimental"}
# Defaults outside the pinned trees. They add no header path and no flag to anything compiled
# here: libdrm's source list, and two that only reach shared libraries taken from the image.
ABSENT_DEFAULTS = {"libdrm_sources", "hidl-module-defaults", "apex-lowest-min-sdk-version"}

HAL = "hardware/interfaces"
# name: (source directory, version, minimum SDK, imports). aidl_interface declares none of
# these libraries in Android.bp. It generates them, each re-exporting the headers of its imports.
AIDL = {
    "android.hardware.common-V2-ndk":
        (f"{HAL}/common/aidl/aidl_api/android.hardware.common/2", 2, "29", []),
    "android.hardware.graphics.common-V7-ndk":
        (f"{HAL}/graphics/common/aidl/aidl_api/android.hardware.graphics.common/7", 7, "29",
         ["android.hardware.common-V2-ndk"]),
    "android.hardware.drm.common-V1-ndk":
        (f"{HAL}/drm/common/aidl/aidl_api/android.hardware.drm.common/1", 1, "34", []),
    "android.hardware.graphics.composer3-V6-ndk":
        (f"{HAL}/graphics/composer/aidl", 6, "current",
         ["android.hardware.graphics.common-V7-ndk", "android.hardware.common-V2-ndk",
          "android.hardware.drm.common-V1-ndk"]),
}
# composer3 V6 is not frozen. With RELEASE_AIDL_USE_UNFROZEN false, as in cp4a, the library
# is generated to behave as the last frozen version.
AIDL_PREVIOUS = {"android.hardware.graphics.composer3-V6-ndk":
                 f"{HAL}/graphics/composer/aidl/aidl_api/android.hardware.graphics.composer3/5"}
HIDL = ["android.hidl.base@1.0", "android.hidl.manager@1.0", "android.hidl.manager@1.1",
        "android.hidl.manager@1.2", "android.hidl.safe_union@1.0",
        *(f"android.hardware.graphics.{name}@{version}" for name, versions in (
            ("common", ("1.0", "1.1", "1.2")), ("composer", ("2.1", "2.2")),
            ("mapper", ("2.0", "2.1", "3.0", "4.0")), ("allocator", ("2.0", "3.0", "4.0")))
          for version in versions)]
# The mesa genrules the compiled sources read. The header and _impl modules run the same
# generator twice, as in Soong.
GENRULES = ["shader_stats.h", "u_format_gen.h", "u_format_pack.h", "format_srgb", "u_format_table.c",
            "vk_dispatch_table_headers", "vk_dispatch_table_impl", "vk_enum_to_str_headers",
            "vk_enum_to_str_impl", "vk_extensions_headers", "vk_extensions_impl", "vk_struct_type_cast"]
PYTHON_LIBS = ["external/python/mako", "external/python/markupsafe/src", "external/python/pyyaml/lib"]
# name: (symbol file, llndk.unversioned)
LLNDK = {
    "libc": ("bionic/libc/libc.map.txt", False),
    "libm": ("bionic/libm/libm.map.txt", False),
    "libdl": ("bionic/libdl/libdl.map.txt", False),
    "liblog": ("system/logging/liblog/liblog.map.txt", False),
    "libbinder_ndk": ("frameworks/native/libs/binder/ndk/libbinder_ndk.map.txt", False),
    "libnativewindow": ("frameworks/native/libs/nativewindow/libnativewindow.map.txt", True),
    "libsync": ("system/core/libsync/libsync.map.txt", False),
}
# android.GetApiLevelsMap. This build has no preview codenames.
API_LEVELS = ('{"Baklava":36,"CANARY":10000,"CinnamonBun":37,"G":9,"I":14,"J":16,"J-MR1":17,'
              '"J-MR2":18,"K":19,"L":21,"L-MR1":22,"M":23,"N":24,"N-MR1":25,"O":26,"O-MR1":27,'
              '"P":28,"Q":29,"R":30,"S":31,"S-V2":32,"Tiramisu":33,"UpsideDownCake":34,'
              '"VanillaIceCream":35}')

RUST_GLOBAL_FLAGS = shlex.split(
    "-Z unstable-options -Z stack-protector=strong -Z remap-cwd-prefix=. -C debuginfo=2 "
    "-C opt-level=3 -C overflow-checks=on -C force-unwind-tables=yes -C symbol-mangling-version=v0 "
    "--color=always -Z dylib-lto -Z link-native-libraries=no -Z force-unstable-if-unmarked --cfg soong")
# Arm64RustFlags, the empty armv8-a variant flags, deviceGlobalRustFlags, then thin LTO.
RUST_DEVICE_FLAGS = shlex.split(
    "-C force-frame-pointers=y -C panic=abort -Z debug-info-for-profiling "
    "-Z tls-model=global-dynamic -Z has-thread-local=yes -C relocation-model=pic -C lto=thin")
RUST_TOOLCHAIN_TYPES = ("rust_toolchain_library_rlib", "rust_toolchain_library")


def third_party(path):
    """android.IsThirdPartyPath"""
    if re.match(r"(vendor/[^/]*google[^/]*|hardware/google|hardware/interfaces|"
                r"hardware/libhardware[^/]*|hardware/ril)/", path + "/"):
        return False
    return (path + "/").startswith(("external/", "vendor/", "hardware/"))


def shell_words(flags):
    """Split module flags as the shell does after proptools.ShellEscape.

    A flag holding a character the shell treats specially is quoted whole, so -DX="y" keeps
    its quotes. Spaces do not count: "-Xclang -target-feature" becomes two arguments.
    """
    words = []
    for flag in flags:
        words += [flag] if re.search(r"[^A-Za-z0-9_@%+=:,./ -]", flag) else flag.split()
    return words


def last_unique(items):
    return list(reversed(dict.fromkeys(reversed(items))))


def order_static(libraries, dependencies):
    """cc.go orderStaticModuleDeps: a library precedes every library it depends on."""
    def closure(name, seen):
        result = []
        for dependency in dependencies(name):
            if dependency not in seen:
                result += [dependency, *closure(dependency, seen | {dependency})]
        return result

    sequence = []
    for library in dict.fromkeys(libraries):
        sequence += [library, *closure(library, {library})]
    return [name for name in last_unique(sequence) if name in libraries]


def unique_flags(flags):
    """Drop repeated include flags. -isystem takes its directory as a second argument."""
    seen, result, position = set(), [], 0
    while position < len(flags):
        size = 2 if flags[position] == "-isystem" else 1
        key = tuple(flags[position:position + size])
        if key not in seen:
            seen.add(key)
            result += key
        position += size
    return result


def object_name(source):
    return re.sub(r"[/\\]", "_", os.path.splitext(source)[0]) + ".o"


class Build:
    def __init__(self, root, jobs=4):
        self.root = Path(root)
        self.jobs = jobs
        self.bp = blueprint.Tree(root, prune={OUT, CLANG, f"{RUST}/{RUST_VERSION}"}, absent=ABSENT_DEFAULTS)
        self.warnings = []
        self.crates = {}

    def run(self, *command, env=None, stdout=None):
        """Run in the tree. PWD makes clang record an empty compilation directory, as Soong's $relPwd.

        The caller's environment stays out. CPATH, CCC_OVERRIDE_OPTIONS or LD_PRELOAD would change
        a patched build after the control build passed without them.
        """
        environment = {k: os.environ[k] for k in ("PATH", "HOME", "TMPDIR") if k in os.environ}
        environment |= {"PWD": "/proc/self/cwd", "PYTHONDONTWRITEBYTECODE": "1"}
        result = subprocess.run([str(c) for c in command], cwd=self.root, env={**environment, **(env or {})},
                                stdout=stdout or subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if result.returncode:
            sys.stderr.write((result.stdout or "") + result.stderr)
            raise subprocess.CalledProcessError(result.returncode, [str(c) for c in command])
        return result

    def each(self, function, items):
        with ThreadPoolExecutor(self.jobs) as pool:
            return list(pool.map(function, items))

    def directory(self, *parts):
        path = self.root.joinpath(*parts)
        path.mkdir(parents=True, exist_ok=True)
        return os.path.join(*parts)

    # Generated sources

    def aidl(self):
        def last_line(folder):
            return (self.root / folder / ".hash").read_text().splitlines()[-1]

        commands = []
        for name, (base, version, minimum, imports) in AIDL.items():
            flags, digest = [], "notfrozen"
            if name in AIDL_PREVIOUS:
                previous = AIDL_PREVIOUS[name]
                flags = ["-Weverything", "-Wno-missing-permission-annotation",
                         f"--previous_api_dir={previous}", "--previous_hash", last_line(previous)]
            else:
                digest = last_line(base)
            out = self.directory(OUT, "gen/aidl", name)
            flags += ["--structured", "--version", version, "--hash", digest, "--stability", "vintf",
                      "--min_sdk_version", minimum, "-h", f"{out}/include", "-o", f"{out}/src",
                      *(f"-I{AIDL[i][0]}" for i in imports), f"-N{base}"]
            for source in sorted((self.root / base / "android").rglob("*.aidl")):
                commands.append([f"{TOOLS}/aidl", "--lang=ndk", *flags, source.relative_to(self.root)])
        self.each(lambda command: self.run(*command), commands)

    def hidl(self):
        out = self.directory(OUT, "gen/hidl/include")
        # One at a time: -R also writes the packages each one imports.
        for package in HIDL:
            self.run(f"{TOOLS}/hidl-gen", "-R", "-p", ".", "-o", out, "-L", "c++-headers", "-r",
                     f"android.hardware:{HAL}", "-r", "android.hidl:system/libhidl/transport", package)

    def genrule(self, name):
        """Run a genrule's own command. Its tool is a Python program with pinned libraries."""
        rule = self.bp.module(name)
        out = f"{OUT}/gen/genrule/{name}"

        def location(match):
            label = match[1]
            if label in rule.get("tools", []):
                tool = self.bp.module(label)
                return shlex.join([sys.executable, "-s", f"{tool['_dir']}/{tool['main']}"])
            if label.startswith(":"):
                group = self.bp.module(label[1:])
                source, = group["srcs"]
                return f"{group['_dir']}/{source}"
            return f"{out}/{label}" if label in rule["out"] else f"{rule['_dir']}/{label}"

        command = re.sub(r"\$\(location ([^)]+)\)", location, rule["cmd"]).replace("$(genDir)", out)
        if "$(" in command:
            raise ValueError(f"unsupported genrule command in {name}: {rule['cmd']}")
        for output in rule["out"]:
            self.directory(os.path.dirname(f"{out}/{output}"))
        self.run("sh", "-c", command, env={"PYTHONPATH": os.pathsep.join(PYTHON_LIBS)})

    def generate(self):
        done = self.root / OUT / "gen/done"
        if not done.exists():
            self.aidl()
            self.hidl()
            self.each(self.genrule, GENRULES)
            done.touch()

    def exists(self, path):
        return (self.root / path).exists()

    # C and C++

    def include_flags(self, entry):
        if isinstance(entry, str):
            return [f"-I{entry}"]
        kind, name = entry
        if kind == "system":
            return ["-isystem", name]
        if kind == "missing" and name in AIDL:
            flags = [f"-I{OUT}/gen/aidl/{n}/include" for n in (name, *AIDL[name][3])]
            # Every generated NDK library also exports libbinder_ndk's headers.
            return flags + [f for e in self.bp.exported("libbinder_ndk") for f in self.include_flags(e)]
        if kind == "missing":
            if name not in UNUSED_HEADERS:
                raise ValueError(f"no source for the headers of {name}")
            return []
        if "@" in name:
            return [f"-I{OUT}/gen/hidl/include"]
        try:
            rule = self.bp.module(name)
        except KeyError:
            # A generated header nothing here includes. Only its include path remains.
            return [f"-I{OUT}/gen/genrule/{name}"]
        return ["-I" + os.path.normpath(f"{OUT}/gen/genrule/{name}/{d}")
                for d in rule.get("export_include_dirs", ["."])]

    def flags(self, module):
        """Compiler arguments for C, C++ and assembly sources of one module."""
        folder, kind = module["_dir"], module["_type"]
        external = third_party(folder)
        common = ["-nostdlibinc", "-D__ANDROID_VNDK__", "-D__ANDROID_VENDOR__",
                  f"-D__ANDROID_VENDOR_API__={VENDOR_API}", "-D__ANDROID_APEX__", *ARM64_CFLAGS,
                  *COMMON_GLOBAL_CFLAGS, *DEVICE_GLOBAL_CFLAGS, *(EXTERNAL_CFLAGS if external else []),
                  *ARCH_CFLAGS]
        target = ["-target", TRIPLE + SDK]
        global_c = ["-fstack-protector-strong", "-mbranch-protection=standard", *target]
        if not folder.startswith("external/"):
            global_c.append("-DANDROID_STRICT")
        if kind == "cc_binary":
            global_c.append("-fPIE")
        elif kind != "cc_object":
            global_c.append("-fPIC")

        # Local.CommonFlags: a library's own exports, local and root include directories, the
        # module directory, then what its dependencies export.
        includes = []
        if kind not in ("cc_binary", "cc_object"):
            includes += [os.path.normpath(f"{folder}/{d}") for d in module.get("export_include_dirs", [])]
        includes += [os.path.normpath(f"{folder}/{d}") for d in module.get("local_include_dirs", [])]
        includes += module.get("include_dirs", [])
        if module.get("include_build_directory", True):
            includes.append(folder)
        includes += self.bp.includes(module["name"])
        includes += LIBCXX_INCLUDES + [("system", d) for d in BIONIC_INCLUDES]
        include_flags = unique_flags([f for entry in includes for f in self.include_flags(entry)])

        cflags = shell_words(module.get("cflags", []))
        cppflags = shell_words(module.get("cppflags", []))
        lto = [] if (module.get("lto") or {}).get("never") else LTO_CFLAGS
        if kind == "cc_object":
            # cc/object.go: objects take no part in LTO and get -fno-addrsig for ld -r.
            lto = []
            cflags.append("-fno-addrsig")
        # Warnings stay warnings under device/ and vendor/. Elsewhere Soong adds -Werror.
        strict = not (folder + "/").startswith(("device/", "vendor/"))
        if strict and not {"-Werror", "-Wno-error"} & {*cflags, *cppflags}:
            cflags.insert(0, "-Werror")
        no_override = NO_OVERRIDE_CFLAGS + (NO_OVERRIDE_EXTERNAL_CFLAGS if external else [])
        return {
            ".c": [*common, *global_c, *include_flags, *cflags, *lto, f"-std={module.get('c_std', 'gnu23')}",
                   *shell_words(module.get("conlyflags", [])), *no_override],
            ".cpp": [*common, *global_c, *GLOBAL_CPPFLAGS, *include_flags, *cflags, *lto,
                     f"-std={module.get('cpp_std', 'gnu++23')}", *cppflags,
                     "-frtti" if module.get("rtti") else "-fno-rtti", *no_override],
            ".S": [*common, *target, *GLOBAL_ASFLAGS, *include_flags,
                   *shell_words(module.get("asflags", [])), *lto],
        }

    def sources(self, module):
        """(path, object name) pairs. A ":name" entry expands in place, as in Soong."""
        result = []
        for source in module.get("srcs", []):
            if source in module.get("exclude_srcs", []):
                continue
            if not source.startswith(":"):
                result.append((f"{module['_dir']}/{source}", source))
                continue
            reference = self.bp.module(source[1:])
            if reference["_type"] == "filegroup":
                result += [(f"{reference['_dir']}/{s}", f"{reference['name']}/{s}") for s in reference["srcs"]]
            else:
                result += [(f"{OUT}/gen/genrule/{reference['name']}/{o}", "gen/" + os.path.basename(o))
                           for o in reference["out"] if o.endswith((".c", ".cc", ".cpp"))]
        return result

    def compile(self, name, report=False):
        """Compile a module's sources and return its objects in source order."""
        module = self.bp.module(name)
        flags = self.flags(module)
        folder = self.directory(OUT, "obj", name)

        def one(job):
            source, label = job
            suffix = os.path.splitext(source)[1]
            kind = suffix if suffix in (".c", ".S") else ".S" if suffix == ".s" else ".cpp"
            output = f"{folder}/{object_name(label)}"
            compiler = f"{CLANG}/bin/clang" if kind != ".cpp" else f"{CLANG}/bin/clang++"
            result = self.run(compiler, "-c", *flags[kind], "-o", output, source)
            if report and result.stderr:
                self.warnings.append(result.stderr)
            return output

        return self.each(one, self.sources(module))

    def is_rust(self, name):
        return self.bp.module(name)["_type"].startswith("rust_")

    def objects(self, name):
        """A static library's members: its own objects, then those of its whole static libraries."""
        result = self.compile(name)
        for dependency in self.bp.module(name).get("whole_static_libs", []):
            if not self.is_rust(dependency):
                result += self.objects(dependency)
        return result

    def archive(self, name):
        if name in PREBUILT_STATIC:
            return PREBUILT_STATIC[name]
        output = f"{self.directory(OUT, 'lib')}/{name}.a"
        if not self.exists(output):
            self.run(f"{CLANG}/bin/llvm-ar", "crsPD", output, *self.objects(name))
        return output

    def object(self, name):
        """cc_object: one object, or a partial link when the module names other objects."""
        output = f"{self.directory(OUT, 'lib')}/{name}.o"
        if self.exists(output):
            return output
        objects = self.compile(name) + [self.object(o) for o in self.bp.module(name).get("objs", [])]
        if len(objects) == 1:
            self.run("cp", objects[0], output)
            return output
        partial = f"{self.directory(OUT, 'obj', name)}/{name}.addrsig.o"
        self.run(f"{CLANG}/bin/clang++", "-fuse-ld=lld", "-nostdlib", "-no-pie", "-Wl,-r", *objects,
                 "-o", partial, "-target", TRIPLE + SDK, *ARM64_LDFLAGS)
        # ld -r invalidates .llvm_addrsig, so Soong's noAddrSig rule removes it.
        self.run(f"{CLANG}/bin/llvm-objcopy", "--remove-section=.llvm_addrsig", partial, output)
        return output

    def llndk_stubs(self):
        """Stub libraries from ndkstubgen, the link inputs Soong gives a vendor binary."""
        folder = self.directory(OUT, "llndk")
        if all(self.exists(f"{folder}/{name}.so") for name in LLNDK):
            return
        (self.root / folder / "api_levels.json").write_text(API_LEVELS)

        def stub(item):
            name, (symbols, unversioned) = item
            gen = self.directory(folder, "gen", name)
            self.run(sys.executable, "-s", "-c", "import ndkstubgen; ndkstubgen.main()", "--arch", "arm64",
                     "--api", SDK, "--api-map", f"{folder}/api_levels.json", "--llndk", symbols,
                     f"{gen}/stub.c", f"{gen}/stub.map", f"{gen}/abi_symbol_list.txt",
                     env={"PYTHONPATH": "build/soong/cc"})
            target = ["-target", TRIPLE + SDK]
            self.run(f"{CLANG}/bin/clang", *target, "-nostdlibinc", "-O2", "-fPIC", "-fno-builtin",
                     *STUB_CFLAGS, "-c", f"{gen}/stub.c", "-o", f"{gen}/stub.o")
            version = [] if unversioned else [f"-Wl,--version-script,{gen}/stub.map"]
            self.run(f"{CLANG}/bin/clang", *target, "-fuse-ld=lld", "-nostdlib", "-shared",
                     f"-Wl,-soname,{name}.so", "-Wl,--build-id=md5", *version, f"{gen}/stub.o",
                     "-o", f"{folder}/{name}.so")

        self.each(stub, LLNDK.items())

    # Rust

    def crate(self, name, host=False):
        """Build one crate as an rlib or proc macro. Returns (module, path, link directories)."""
        module = self.bp.module(name)
        toolchain = module["_type"] in RUST_TOOLCHAIN_TYPES
        macro = module["_type"] == "rust_proc_macro"
        host = host or macro or module["_type"] == "rust_library_host"
        if (name, host) in self.crates:
            return self.crates[name, host]
        # One directory per module: the sysroot and external/ both have cfg_if and libc.
        folder = self.directory(OUT, "rust", "host" if host else "device", name)
        externs, directories = [], []
        # aliases stand in for Cargo's dependency renames: "crate:name used in the source".
        alias = dict(entry.split(":", 1) for entry in module.get("aliases", []))
        dependencies = [(d, host) for d in module.get("rustlibs", []) + module.get("rlibs", [])]
        if not host and not module.get("no_stdlibs"):
            dependencies.append(("libstd", False))
        dependencies += [(d, True) for d in module.get("proc_macros", [])]
        for dependency, for_host in dependencies:
            other, path, more = self.crate(dependency, for_host)
            crate = other["crate_name"]
            externs += ["--extern", f"{alias.get(crate, crate)}={path}"]
            directories += [d for d in (os.path.dirname(path), *more) if d not in directories]

        environment = {"ANDROID_RUST_VERSION": RUST_VERSION, "TARGET_BUILD_VARIANT": "userdebug",
                       "RUSTC_ICE": "0"}
        if toolchain:
            # rustSetToolchainSource: <module directory>/<version>/<toolchain_crate_root>
            root = os.path.normpath(f"{RUST}/{RUST_VERSION}/{module['toolchain_crate_root']}")
            environment["OUT_DIR"] = "out/"
            if module["crate_name"] == "std":
                environment["STD_ENV_ARCH"] = "aarch64"
        else:
            root = f"{module['_dir']}/{module.get('crate_root', 'src/lib.rs')}"
        if module.get("cargo_env_compat"):
            crate, version = module["crate_name"], module.get("cargo_pkg_version", "")
            environment.update(CARGO_CRATE_NAME=crate, CARGO_MANIFEST_DIR=module["_dir"], CARGO_PKG_NAME=crate)
            if version:
                environment["CARGO_PKG_VERSION"] = version
            if version.count(".") == 2:
                parts = zip(("MAJOR", "MINOR", "PATCH"), version.split("."))
                environment.update({f"CARGO_PKG_VERSION_{k}": v for k, v in parts})
        for source in module.get("srcs", []):
            # A generated source is a checked-in file that a genrule copies. Crates include!
            # it from OUT_DIR.
            rule = self.bp.module(source.removeprefix(":"))
            if not source.startswith(":") or rule["cmd"] != "cp $(in) $(genDir)":
                raise ValueError(f"unsupported Rust source in {name}: {source}")
            # Absolute, as rustc_wrapper makes it. -Z remap-cwd-prefix hides the tree's location.
            environment["OUT_DIR"] = os.path.realpath(self.root / self.directory(folder, "out"))
            for output in rule["out"]:
                data = (self.root / rule["_dir"] / "out" / output).read_bytes()
                Path(environment["OUT_DIR"], output).write_bytes(data)

        if host:
            # Host crates only run inside rustc and never reach the device binary.
            flags = [*RUST_GLOBAL_FLAGS, "-C", "relocation-model=pic"]
        else:
            flags = RUST_GLOBAL_FLAGS + RUST_DEVICE_FLAGS
        # external/ and prebuilts/ use the "none" lint set.
        flags += ["--cap-lints", "allow", *shell_words(module.get("flags", [])),
                  "--edition=" + module.get("edition", "2024")]
        for feature in module.get("features", []):
            flags += ["--cfg", f'feature="{feature}"']
        if not host:
            flags += ["--cfg", "android_vndk", "--cfg", "android_vendor"]
        for cfg in module.get("cfgs", []):
            flags += ["--cfg", cfg]
        # The module name, then the std linkage. These two values decide the hash in every
        # symbol name of the crate. Toolchain libraries get only the first.
        flags += ["-C", f"metadata={name}"]
        if macro:
            output = f"{folder}/lib{module['crate_name']}.so"
            flags += ["--crate-type=proc-macro", "--extern", "proc_macro",
                      "-C", f"linker={CLANG}/bin/clang", "-C", "link-arg=-fuse-ld=lld", "-C", "link-arg=-nostdlib"]
        else:
            output = f"{folder}/lib{module['crate_name']}.rlib"
            flags += ([] if toolchain else ["-C", "metadata=rlib-std"]) + ["--crate-type=rlib"]
        flags.append("--crate-name=" + module["crate_name"])
        if not host:
            flags += [f"--target={TRIPLE}", "--sysroot=/dev/null"]
        self.run(f"{RUST}/{RUST_VERSION}/bin/rustc", "--emit", "link", "-o", output, root, *externs,
                 *(a for d in directories for a in ("-L", d)), *flags, "-C", "codegen-units=1",
                 env=environment)
        self.crates[name, host] = (module, output, directories)
        return self.crates[name, host]

    def rust_staticlib(self, crates, owner):
        """cc/builder.go GenerateRustStaticlib: one staticlib per binary for its Rust crates."""
        folder = self.directory(OUT, "rust")
        if self.exists(f"{folder}/librustlibs.a"):
            return f"{folder}/librustlibs.a"
        lines, externs, directories = ["// @Soong generated Source", "#![no_std]"], [], []
        for name in crates:
            module, path, more = self.crate(name)
            lines.append(f"extern crate {module['crate_name']};")
            externs += ["--extern", f"{module['crate_name']}={path}"]
            directories += [d for d in (os.path.dirname(path), *more) if d not in directories]
        (self.root / folder / "librustlibs.rs").write_text("\n".join(lines))
        self.run(f"{RUST}/{RUST_VERSION}/bin/rustc", "--emit", "link", "-o", f"{folder}/librustlibs.a",
                 f"{folder}/librustlibs.rs", *externs, *(a for d in directories for a in ("-L", d)),
                 *RUST_GLOBAL_FLAGS, *RUST_DEVICE_FLAGS, "-C", f"metadata={owner}",
                 "--crate-type=staticlib", "--crate-name=generated_rust_staticlib", f"--target={TRIPLE}",
                 "--sysroot=/dev/null", "-C", "codegen-units=1",
                 env={"ANDROID_RUST_VERSION": RUST_VERSION, "TARGET_BUILD_VARIANT": "userdebug",
                      "RUSTC_ICE": "0"})
        return f"{folder}/librustlibs.a"

    # Link

    def static_dependencies(self, name):
        if name in PREBUILT_STATIC:
            return []
        module = self.bp.module(name)
        return [d for d in module.get("static_libs", []) + module.get("whole_static_libs", [])
                if d in PREBUILT_STATIC or self.bp.files(d)]

    def rust_crates(self, name, seen=None):
        """The Rust libraries among a module's static dependencies, in the order found."""
        seen = set() if seen is None else seen
        result = []
        for dependency in self.static_dependencies(name):
            if dependency not in seen and dependency not in PREBUILT_STATIC:
                seen.add(dependency)
                result += [dependency] if self.is_rust(dependency) else self.rust_crates(dependency, seen)
        return result

    def link(self, name, shared):
        """Link a cc_binary. `shared` maps a library name to the file to link against."""
        module = self.bp.module(name)
        objects = self.compile(name, report=True)
        whole = [self.archive(n) for n in module.get("whole_static_libs", [])]
        # libc++demangle comes from the STL. Soong then sorts the list by dependency.
        static = order_static(module.get("static_libs", []) + ["libc++demangle"], self.static_dependencies)
        static = [self.archive(n) for n in static]
        crates = self.rust_crates(name)
        if crates:
            static.append(self.rust_staticlib(crates, name))
        libraries = last_unique(module.get("shared_libs", [])) + SYSTEM_SHARED
        folder = self.directory(OUT, "bin")
        unstripped = f"{folder}/{name}.unstripped"
        self.run(
            f"{CLANG}/bin/clang++", self.object("crtbegin_dynamic"), *objects, "-Wl,--whole-archive", *whole,
            "-Wl,--no-whole-archive", *static, "-Wl,--start-group", BUILTINS, "-Wl,--end-group",
            *(shared[library] for library in libraries), self.object("crtend_android"), "-o", unstripped,
            "-target", TRIPLE + SDK, *DEVICE_LDFLAGS, "-Wl,--no-undefined",
            # The toolchain repeats the architecture flags.
            *ARM64_LDFLAGS, *ARM64_LDFLAGS, "-Wl,--fix-cortex-a53-843419",
            "-Wl,--pack-dyn-relocs=android+relr", "-Wl,--use-android-relr-tags",
            "-Wl,-dynamic-linker,/system/bin/linker64", "-pie", "-nostdlib", "-Bdynamic", "-Wl,--gc-sections",
            "-Wl,-z,nocopyreloc", *LTO_CFLAGS, "-Wl,-plugin-opt,-import-instr-limit=5",
            "-Wl,-mllvm,-regalloc-enable-advisor=release", f"-Wl,--exclude-libs={os.path.basename(BUILTINS)}")
        # cmd/strip doStripKeepMiniDebugInfoLinux
        stripped = f"{folder}/{name}"
        self.run(f"{CLANG}/bin/llvm-strip", "--strip-all", "--keep-section=.ARM.attributes",
                 "--remove-section=.comment", unstripped, "-o", stripped)
        self.run(f"{CLANG}/bin/llvm-objcopy", "--decompress-debug-sections", unstripped, f"{stripped}.debug")
        self.run(f"{TOOLS}/create_minidebuginfo", f"{stripped}.debug", f"{stripped}.xz")
        self.run(f"{CLANG}/bin/llvm-objcopy", "--add-section", f".gnu_debugdata={stripped}.xz", stripped)
        for suffix in (".debug", ".xz"):
            (self.root / (stripped + suffix)).unlink()
        return stripped, libraries
