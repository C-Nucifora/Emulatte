"""Read literal player properties and partition copies without an AOSP checkout."""

import re

STOCK_AUDIO = {"audio_policy_configuration.xml", "bluetooth_with_le_audio_policy_configuration_7_0.xml"}


def add_settings(data, path):
    # The product uses literal lists. Reject Make expressions in those lists
    # so a new variable cannot end up verbatim in build.prop.
    for line in path.read_text().replace("\\\n", " ").splitlines():
        line = line.partition("#")[0].strip()
        match = re.fullmatch(r"(PRODUCT_\w+_PROPERTIES|PRODUCT_COPY_FILES|LOCAL_AUDIO_PRODUCT_COPY_FILES)"
                             r"\s*(?:\+=|:=|=)\s*(.*)", line)
        if not match:
            continue
        variable, values = match.groups()
        if variable.endswith("_PROPERTIES"):
            part = variable[len("PRODUCT_"):-len("_PROPERTIES")].lower()
            props = data["properties"].setdefault(part, {})
            for item in values.split():
                key, sep, value = item.partition("=")
                if not sep or "$" in item or key in props:
                    raise ValueError(f"{path}: duplicate or unsupported property {item}")
                props[key] = value
        else:
            for item in values.split():
                src, _, dest = item.partition(":")
                out = re.fullmatch(r"\$\(TARGET_COPY_OUT_(\w+)\)/(.+)", dest)
                if not out or "$" in src:
                    raise ValueError(f"{path}: unsupported copy {item}")
                # The pinned image already supplies the two unmodified audio policies.
                filename = src.rsplit("/", 1)[-1]
                if (filename in STOCK_AUDIO and
                        src == f"device/google/cuttlefish/shared/config/audio/policy/{filename}" and
                        dest == f"$(TARGET_COPY_OUT_VENDOR)/etc/{filename}"):
                    continue
                if not src.startswith("vendor/emulatte/"):
                    raise ValueError(f"{path}: no checkout source for {src}")
                data["files"].append({
                    "source": "Android/" + src.removeprefix("vendor/emulatte/"),
                    "destination": f"{out[1].lower()}/{out[2]}",
                })
