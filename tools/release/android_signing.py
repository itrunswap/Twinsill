"""Materialize Android signing files in the runner's private temporary directory."""

import base64
import binascii
import os
import secrets
import subprocess
import sys
from pathlib import Path


def property_value(value):
    # Gradle reads java.util.Properties from an ISO-8859-1 stream. Escape
    # literal backslashes, leading whitespace and non-ASCII UTF-16 units.
    if not value.strip() or any(ch in value for ch in "\r\n\0"):
        raise ValueError("Signing properties must be nonempty single-line values")
    escaped = []
    for ch in value:
        if ch in " \\":
            escaped.append("\\" + ch)
        elif "!" <= ch <= "~":
            escaped.append(ch)
        else:
            units = ch.encode("utf-16-be").hex()
            escaped.extend("\\u" + units[i:i + 4] for i in range(0, len(units), 4))
    return "".join(escaped)


def prepare(directory, env):
    keystore = directory / "twinsill.jks"
    encoded = env.get("ANDROID_KEYSTORE_BASE64", "")
    store = env.get("ANDROID_KEYSTORE_PASSWORD", "")
    alias = env.get("ANDROID_KEY_ALIAS", "")
    key = env.get("ANDROID_KEY_PASSWORD", "")
    if encoded:
        if not all((store, alias, key)):
            raise ValueError("Configure ANDROID_KEYSTORE_PASSWORD, ANDROID_KEY_ALIAS and ANDROID_KEY_PASSWORD")
        try:
            data = base64.b64decode("".join(encoded.split()), validate=True)
        except (ValueError, binascii.Error):
            raise ValueError("Invalid ANDROID_KEYSTORE_BASE64") from None
        if not data:
            raise ValueError("Empty ANDROID_KEYSTORE_BASE64")
        with keystore.open("xb") as file:
            file.write(data)
    else:
        if (env.get("GITHUB_EVENT_NAME") != "workflow_dispatch"
                or not env.get("GITHUB_REF", "").startswith("refs/heads/")
                or env.get("PREVIEW_ONLY") != "true" or store or alias or key):
            raise ValueError("Configure all four Android signing secrets, including ANDROID_KEYSTORE_BASE64")
        print("::warning::Temporary Android preview key. This APK cannot upgrade other builds.", flush=True)
        store = key = secrets.token_hex(24)
        alias = "preview"
        subprocess.run([
            "keytool", "-genkeypair", "-keystore", keystore, "-storetype", "JKS",
            "-storepass:env", "PREVIEW_PASSWORD", "-keypass:env", "PREVIEW_PASSWORD",
            "-alias", alias, "-keyalg", "RSA", "-keysize", "2048", "-validity", "3650",
            "-dname", "CN=Twinsill Preview",
        ], check=True, env={**os.environ, "PREVIEW_PASSWORD": store})

    values = {"storeFile": keystore.name, "storePassword": store, "keyAlias": alias, "keyPassword": key}
    with (directory / "signing.properties").open("x", encoding="ascii", newline="\n") as config:
        for name, value in values.items():
            config.write(f"{name}={property_value(value)}\n")


if __name__ == "__main__":
    os.umask(0o077)
    try:
        prepare(Path(sys.argv[1]), os.environ)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Android signing failed: {error}")
