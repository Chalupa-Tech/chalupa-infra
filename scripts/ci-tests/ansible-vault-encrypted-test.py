#!/usr/bin/env python3
"""No committed Ansible variable file may hold a secret in plain text.

This repository is public. The wg0 private keys of three gateways were
committed in plain-text vault.yml files from March to December 2026, with no
check for it. Two rules over the tracked files:

1. A file under ansible/ named vault.<ext> or *.vault, or vault* in the
   inventory or a vars, defaults, group_vars or host_vars directory (any case),
   is one whole Ansible Vault payload: header, salt, HMAC and ciphertext of the
   right sizes.
2. In every other file under ansible/inventory/, whatever its name, a variable
   named like a secret (vault_*, *key, *password*, *token*, *salt, ...), and
   everything nested under it, is a `{{ variable }}` reference or an inline
   `!vault` payload, never a literal. Names ending in _file, _path, _name or
   _ttl describe a secret and are exempt, unless vault_*. The fields of a
   mapping under `secrets:` are judged by their own names (managed_apps lists
   paths there).
   What the check cannot read in full fails: a file that is not a YAML mapping
   or list (INI is not; JSON is), a symlink, and YAML aliases.

Not checked: that a payload decrypts (the deploy does, with the password CI's
pull requests do not have); a secret under a name that does not say so; and
literals in roles, playbooks and templates. MinIO access keys are names here
(group_vars/all/vars.yml), so *access_key is not on the list.

Prints file names, variable names and lines, never a value.
Run from anywhere: python3 scripts/ci-tests/ansible-vault-encrypted-test.py
Needs git and PyYAML. Exits 1 and names each problem.
"""
import binascii
import os
import pathlib
import re
import subprocess
import sys
import tempfile

import yaml

REPO = pathlib.Path(__file__).resolve().parents[2]
HEADER = re.compile(rb"\$ANSIBLE_VAULT;1\.[12];AES256(;[^;\s]+)?")
VAULT_NAME = re.compile(
    r"(^|/)vault(\.[^/]*)?$|\.vault(\.[^/]*)?$|"
    r"(^ansible/inventory/|/(vars|defaults|group_vars|host_vars)/)(.*/)?vault[^/]*$", re.I)
# Any *key but a public key or an access key (a name here, see above).
SECRET_NAME = re.compile(
    r"^vault_|passw(or)?d|passphrase|secret|token|credential|"
    r"(?<!public)(?<!public_)(?<!access)(?<!access_)key$|"
    r"(^|_)(pass|psk|pwd|salt|pin)$", re.I)
DESCRIBES = re.compile(r"^(?!vault_).*_(file|path|name|ttl)$", re.I)
# One expression that starts with a variable. Quotes only as a subscript
# (x['k']) or empty (default('')): {{ "text" }} and {{ 1234 }} are literals.
REFERENCE = re.compile(
    r"(?!.*(?<!\w)\d)\s*\{\{-?\s*[a-z_]([^{}'\"]|\['\w+'\]|\[\"\w+\"\]|''|\"\")*\}\}\s*", re.I)


def is_payload(data: bytes) -> bool:
    """Header, then hex of: salt, HMAC, AES ciphertext, each hex, by line."""
    header, _, body = data.strip().partition(b"\n")
    if not HEADER.fullmatch(header.strip()):
        return False
    try:
        parts = binascii.unhexlify(b"".join(body.split())).split(b"\n")
        salt, mac, cipher = (binascii.unhexlify(p) for p in parts)
    except ValueError:  # not hex, or not three parts (binascii.Error is one)
        return False
    return (len(salt), len(mac)) == (32, 32) and len(cipher) > 0 and len(cipher) % 16 == 0


def literals(node: yaml.Node, name: str = "") -> list[tuple[str, int]]:
    """The literal values under node that belong to a secret, by line.

    name is the secret-named variable the node is under, if any.
    """
    line = node.start_mark.line + 1
    if node.tag == "!vault":
        whole = isinstance(node, yaml.ScalarNode) and is_payload(node.value.encode())
        return [] if whole else [(name or "!vault", line)]
    if isinstance(node, yaml.MappingNode):
        found = []
        outer = "" if name == "secrets" else name
        for key, value in node.value:
            own = str(key.value)
            secret = SECRET_NAME.search(own) and not DESCRIBES.search(own)
            found += literals(value, outer or (own if secret else ""))
        return found
    if isinstance(node, yaml.SequenceNode):
        return [hit for item in node.value for hit in literals(item, name)]
    plain = node.tag not in ("tag:yaml.org,2002:null", "tag:yaml.org,2002:bool")
    if name and plain and node.value and not REFERENCE.fullmatch(node.value):
        return [(name, line)]
    return []


def variables(name: str, data: bytes) -> list[str]:
    """The problems of an inventory file that is not one whole payload."""
    try:
        text = data.decode()
        if any(isinstance(t, yaml.AliasToken) for t in yaml.scan(text, yaml.SafeLoader)):
            return [f"{name}: has a YAML alias, so not checked"]
        docs = [d for d in yaml.compose_all(text, yaml.SafeLoader) if d]
        if any(isinstance(d, yaml.ScalarNode) and d.value for d in docs):
            return [f"{name}: not a YAML mapping or list, so not checked"]
        return [f"{name}:{line}: {var} is a literal value"
                for doc in docs for var, line in literals(doc)]
    except (yaml.YAMLError, UnicodeDecodeError, RecursionError):
        return [f"{name}: not readable as YAML, so not checked"]


def check(root: pathlib.Path) -> tuple[int, list[str]]:
    """How many files were checked, and a line for each problem."""
    out = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z", "--", "ansible"],
        check=True, capture_output=True,
    ).stdout.decode()
    checked, problems = 0, []
    for name in filter(None, out.split("\0")):
        vault = VAULT_NAME.search(name)
        if not vault and not name.startswith("ansible/inventory/"):
            continue
        checked += 1
        path = root / name
        if path.is_symlink():
            problems.append(f"{name}: a symlink, so not checked")
        # The staged copy, which is what a commit publishes; in CI, the commit.
        elif is_payload(data := subprocess.run(
                ["git", "-C", str(root), "show", f":{name}"],
                check=True, capture_output=True).stdout):
            continue
        elif vault:
            problems.append(f"{name}: not encrypted with Ansible Vault")
        else:
            problems += variables(name, data)
    return checked, problems


def self_test() -> None:
    """The check must fail on each kind of plain text, or a pass means nothing."""
    inner = b"\n".join(binascii.hexlify(os.urandom(n)) for n in (32, 32, 48))
    body = binascii.hexlify(inner)
    good = b"$ANSIBLE_VAULT;1.1;AES256\n" + b"\n".join(
        body[i:i + 80] for i in range(0, len(body), 80)) + b"\n"
    inline = b"a_token: !vault |\n" + b"".join(b"  " + x + b"\n" for x in good.splitlines())
    inv = "ansible/inventory/"
    cases = {  # file: (content, problems expected)
        inv + "host_vars/ok/vault.yml": (good, 0),
        inv + "host_vars/ok/main.yml": (
            b"wg_private_key: \"{{ vault_k }}\"\npublic_key: abc\npassword:\n", 0),
        inv + "host_vars/ok/inline.yml": (inline, 0),
        inv + "host_vars/ok/whole.yml": (good, 0),
        inv + "host_vars/ok/described.yml": (
            b"ansible_ssh_private_key_file: ~/.ssh/id\ntoken_ttl: 1h\n"
            b"a_token: \"{{ vault_a | default('') }}\"\n", 0),
        inv + "host_vars/ok/names.yml": (
            b"a_access_key: name\nsecrets:\n  - path: p\n    data:\n"
            b"      secret_key: \"{{ k }}\"\n", 0),
        inv + "host_vars/ok/id.yml": (good.replace(b"1.1;AES256", b"1.2;AES256;a+b"), 0),
        inv + "host_vars/ok/blank.yml": (b"---\n# nothing yet\n", 0),
        inv + "host_vars/plain/vault.yml": (b"---\nkey: x\n", 1),
        inv + "host_vars/case/Vault.YML": (b"---\nkey: x\n", 1),
        inv + "host_vars/noext/vault": (b"key: x\n", 1),
        inv + "host_vars/json/vault.json": (b'{"key": "x"}\n', 1),
        inv + "host_vars/tail/vault.yml": (good + b"key: x\n", 1),
        inv + "host_vars/empty/vault.yml": (b"", 1),
        inv + "host_vars/head/vault.yml": (good.split(b"\n")[0], 1),
        inv + "host_vars/hex/vault.yml": (b"$ANSIBLE_VAULT;1.1;AES256\n6162\n6364\n", 1),
        "ansible/roles/r/vars/vault_x.yml": (b"key: x\n", 1),
        inv + "host_vars/other.yml": (b"vault_wg: abc\nnested:\n  db_password: x\n", 2),
        inv + "host_vars/mixed.yml": (inline + b"b_token: x\n", 1),
        inv + "host_vars/extensionless": (b"api_key: x\n", 1),
        inv + "host_vars/list.yml": (b"tokens:\n  - x\n  - \"{{ y }}\"\n", 1),
        inv + "host_vars/nested.yml": (b"vault_wg:\n  dpi2:\n    key: x\n", 1),
        inv + "host_vars/under.yml": (b"credentials:\n  value: x\n", 1),
        inv + "host_vars/deep.yml": (b"vault_a:\n  my_token:\n    value: x\n", 1),
        inv + "host_vars/quoted.yml": (b"a_token: \"{{ 'x' }}\"\n", 1),
        inv + "host_vars/alias.yml": (b"a: &a [1]\nb: *a\n", 1),
        inv + "host_vars/cycle.yml": (b"a: &a [*a]\n", 1),
        inv + "host_vars/ini_line": (b"host1 ansible_password=x\n", 1),
        inv + "host_vars/pass.yml": (
            b"ansible_become_pass: x\nwg_psk: x\ndb_pwd: x\nvault_a_name: x\n", 4),
        inv + "host_vars/keys.yml": (
            b"openbao_unseal_key: x\noffsite_b2_key: x\noffsite_crypt_salt: x\n"
            b"wg_public_key: x\nminio_access_key: x\n", 3),
        inv + "host_vars/number.yml": (b"a_pin: \"{{ x | default(1234) }}\"\n", 1),
        inv + "host_vars/ok/subscript.yml": (b"a_key: \"{{ vault_wg['k'] }}\"\n", 0),
        inv + "host_vars/tagged.yml": (b"a: !vault\n  b: x\nc: !vault [x]\n", 2),
        inv + "host_vars/secrets.yml": (b"secrets:\n  - x\n", 1),
        inv + "host_vars/fake.yml": (b"k: !vault |\n  plain\n", 1),
        inv + "host_vars/ini": (b"[a]\nb = c\n: {\n", 1),
    }
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        subprocess.run(["git", "init", "-q", tmp], check=True)
        for name, (data, _) in cases.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_bytes(data)
        for name in ("ansible/vault-password.sh", "ansible/playbooks/vault-rotate.yml"):
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_bytes(b"not a variable file\n")
        (root / inv / "host_vars/link").symlink_to("ok")
        subprocess.run(["git", "-C", tmp, "add", "-A", "-f"], check=True)
        (root / inv / "host_vars/plain/vault.yml").write_bytes(good)  # not staged
        checked, problems = check(root)
    assert f"{inv}host_vars/link: a symlink, so not checked" in problems, problems
    for name, (_, want) in cases.items():
        got = [p for p in problems if p.startswith(name + ":")]
        assert len(got) == want, f"{name}: expected {want} problems, got {got}"
    assert checked == len(cases) + 1, checked  # and the symlink, not the two others


def main() -> int:
    self_test()
    checked, problems = check(REPO)
    if not checked:
        print("no variable files found under ansible/: the check looked at nothing")
        return 1
    for problem in problems:
        print(f"PLAIN TEXT? {problem}")
    if problems:
        print("Encrypt the value (ansible-vault encrypt, or encrypt_string). "
              "One already pushed is public: replace it.")
    print(f"{checked} variable files checked, {len(problems)} problems")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
