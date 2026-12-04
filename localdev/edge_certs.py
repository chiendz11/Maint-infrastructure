"""Export the local edge client certificate to a private Compose bind mount."""

import base64
import json
import os
import ssl
import tempfile
from pathlib import Path

from .common import LOCAL, kube, private_write


def secret_fields(name):
    return json.loads(kube("get", "secret", name, "-o", "json", capture=True))["data"]


def pem(fields, name, label):
    value = base64.b64decode(fields[name], validate=True).decode("ascii")
    if not value.startswith(f"-----BEGIN {label}-----"):
        raise ValueError(f"Unexpected PEM type for {name}")
    return value


def export_edge_certs():
    fields = secret_fields("local-edge-mqtt-client-tls")
    ingress_ca = secret_fields("maintai-root-ca-secret")
    key = base64.b64decode(fields["tls.key"], validate=True).decode("ascii")
    files = {
        "ca.crt": pem(fields, "ca.crt", "CERTIFICATE"),
        "client.crt": pem(fields, "tls.crt", "CERTIFICATE"),
        "client.key": key,
        "idp-ca.crt": pem(ingress_ca, "tls.crt", "CERTIFICATE"),
    }
    target = LOCAL / "tls" / "edge-mqtt"
    if target.is_symlink():
        raise ValueError("Edge certificate directory must not be a symbolic link")
    target.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(target, 0o700)
    (LOCAL / "state" / "edge-simulator").mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.TemporaryDirectory(dir=target.parent) as staging:
        for name, contents in files.items():
            private_write(Path(staging) / name, contents)
        context = ssl.create_default_context(cafile=str(Path(staging) / "ca.crt"))
        context.load_cert_chain(
            certfile=str(Path(staging) / "client.crt"),
            keyfile=str(Path(staging) / "client.key"),
        )
        for name in files:
            os.replace(Path(staging) / name, target / name)
    print("Exported edge MQTT certificate and private key to local/.local/tls/edge-mqtt.")
