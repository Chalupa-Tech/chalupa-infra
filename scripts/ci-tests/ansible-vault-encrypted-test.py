#!/usr/bin/env python3
"""Every committed Ansible vault file must be encrypted.

This repository is public. The wg0 private keys of three gateways were
committed in plain-text vault.yml files from March to December 2026, and
nothing noticed. Checks every tracked vault*.yml or *.vault file under
ansible/, as whole-file Ansible Vault payloads, and prints only file names:
never a line of their content.

Run from anywhere: python3 scripts/ci-tests/ansible-vault-encrypted-test.py
Needs git. Exits 1 and names the files when one is not encrypted.
"""
import pathlib
import re
import subprocess
import sys
import tempfile

REPO = pathlib.Path(__file__).resolve().parents[2]
HEADER = re.compile(rb"\$ANSIBLE_VAULT;1\.[12];AES256(;[\w.-]+)?")
VAULT_NAME = re.compile(r"(^|/)(vault[^/]*\.ya?ml|[^/]*\.vault(\.ya?ml)?)$")


def encrypted(data: bytes) -> bool:
    """The header, then nothing but hex: no plain text before or after."""
    lines = data.rstrip(b"\n").split(b"\n")
    return (
        len(lines) > 1
        and HEADER.fullmatch(lines[0]) is not None
        and all(re.fullmatch(rb"[0-9a-f]+", line) for line in lines[1:])
    )


def check(root: pathlib.Path) -> tuple[list[str], list[str]]:
    """The tracked vault files under ansible/, and those not encrypted."""
    out = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z", "--", "ansible"],
        check=True, capture_output=True,
    ).stdout.decode()
    files = [f for f in out.split("\0") if VAULT_NAME.search(f)]
    return files, [f for f in files if not encrypted((root / f).read_bytes())]


def self_test() -> None:
    """The check must fail on a plain file, or a pass means nothing."""
    good = b"$ANSIBLE_VAULT;1.1;AES256\n6162\n6364\n"
    cases = {
        "ansible/inventory/host_vars/a/vault.yml": (good, True),
        "ansible/inventory/host_vars/b/vault.yml": (b"---\nkey: x\n", False),
        "ansible/inventory/host_vars/c/vault.yaml": (good + b"key: x\n", False),
        "ansible/inventory/group_vars/all/vault_extra.yml": (b"", False),
        "ansible/inventory/host_vars/d/vault.yml": (good.split(b"\n")[0], False),
    }
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        subprocess.run(["git", "init", "-q", tmp], check=True)
        for name, (data, _) in cases.items():
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        (root / "ansible/vars.yml").write_bytes(b"plain: true\n")
        subprocess.run(["git", "-C", tmp, "add", "-A"], check=True)
        files, bad = check(root)
    assert sorted(files) == sorted(cases), files
    assert sorted(bad) == sorted(n for n, (_, ok) in cases.items() if not ok), bad


def main() -> int:
    self_test()
    files, bad = check(REPO)
    if not files:
        print("no vault files found under ansible/: the check looked at nothing")
        return 1
    for name in bad:
        print(f"NOT ENCRYPTED: {name} (run: ansible-vault encrypt {name}; "
              "a secret already pushed is public, so replace it)")
    print(f"{len(files) - len(bad)} of {len(files)} vault files encrypted")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
