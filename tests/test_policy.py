"""CI check: the passwords Terraform generates satisfy the variant password policy
(min length 14, symbol not required) and the app checker agrees."""

import random
import re
import string
from pathlib import Path

from app.security import check_password

ROOT = Path(__file__).resolve().parents[1]


def tfvar(name: str) -> str:
    text = (ROOT / "infra" / "terraform.tfvars").read_text()
    return re.search(rf"^{name}\s*=\s*(\S+)", text, re.M).group(1).strip('"')


def generator_settings() -> dict:
    text = (ROOT / "infra" / "modules" / "secrets" / "main.tf").read_text()
    block = text[text.index('resource "random_password" "db"') :]
    block = block[: block.index("}")]
    get = lambda k: re.search(rf"{k}\s*=\s*(\w+)", block).group(1)  # noqa: E731
    length = int(re.search(r"pw_length\s*=\s*max\((\d+)", text).group(1))
    return {
        "length": max(length, int(tfvar("password_min_length"))),
        "special": get("special") == "true",
        "min_upper": int(get("min_upper")),
        "min_lower": int(get("min_lower")),
        "min_numeric": int(get("min_numeric")),
    }


def fake_random_password(cfg: dict, rng: random.Random) -> str:
    """Same rules as Terraform's random_password."""
    chars = [rng.choice(string.ascii_uppercase) for _ in range(cfg["min_upper"])]
    chars += [rng.choice(string.ascii_lowercase) for _ in range(cfg["min_lower"])]
    chars += [rng.choice(string.digits) for _ in range(cfg["min_numeric"])]
    pool = string.ascii_letters + string.digits + ("!@#$%&*()-_=+[]{}<>:?" if cfg["special"] else "")
    chars += [rng.choice(pool) for _ in range(cfg["length"] - len(chars))]
    rng.shuffle(chars)
    return "".join(chars)


def test_variant_policy_values():
    assert int(tfvar("password_min_length")) == 14
    assert tfvar("password_require_symbol") == "false"


def test_generated_passwords_meet_policy():
    cfg = generator_settings()
    min_len = int(tfvar("password_min_length"))
    require_symbol = tfvar("password_require_symbol") == "true"
    assert cfg["length"] >= min_len
    rng = random.Random(8413)  # noqa: S311 (deterministic test data, not real secrets)
    for _ in range(500):
        pw = fake_random_password(cfg, rng)
        assert check_password(pw, min_len, require_symbol)["ok"], pw


def test_weak_passwords_rejected():
    for weak in ["password", "Recipe2026", "alllowercase123456", "ALLUPPER123456789", "NoDigitsHereAtAll"]:
        assert not check_password(weak, 14, False)["ok"], weak
