"""Postgres major-version parity guard: database, backup image, local dev.

Three places pin a Postgres major, and they have to agree:

  * ``k8s/base/postgres.yaml``: the production database itself.
  * ``backend/Dockerfile.backup``: the backup image, whose ``pg_dump`` /
    ``pg_restore`` must match the server. An older client can't dump a newer
    server at all; a newer client's ``pg_restore`` errors on an older one (17+
    sends ``SET transaction_timeout``, which 15 rejects, so the run exits 1).
  * ``docker-compose.yml``: local development, so dev runs what prod runs.

They drifted once without anyone noticing: Dependabot watches the
``/backend`` Dockerfiles but not ``k8s/`` or the compose file, and #495 moved
the backup image from 15 to 18 while production stayed on 15. Every backup
from then on restored into prod with an error.

A pure file-parsing test (no DB, no Django models) that lives in the suite so
it runs in CI for free, like ``test_monitoring_manifest_parity``. Changing the
major is a data migration, not a tag bump: docs/ops/postgres-major-upgrade.md.
"""

import re
from pathlib import Path

import yaml

# tests/test_postgres_version_parity.py -> repo root is parents[5]:
#   [0]=tests [1]=core [2]=apps [3]=openshiksha [4]=backend [5]=<repo root>
REPO_ROOT = Path(__file__).resolve().parents[5]

# postgres:18-alpine, postgres:18, postgres:18.7-alpine -> "18"
_POSTGRES_MAJOR_RE = re.compile(r"^postgres:(\d+)(?:\.\d+)*(?:-[\w.]+)?$")


def _major(image: str, where: str) -> str:
    match = _POSTGRES_MAJOR_RE.match(image.strip())
    assert match, f"{where}: can't read a Postgres major from image {image!r}"
    return match.group(1)


def _k8s_database_major() -> str:
    path = REPO_ROOT / "k8s" / "base" / "postgres.yaml"
    for doc in yaml.safe_load_all(path.read_text(encoding="utf-8")):
        if doc and doc.get("kind") == "StatefulSet" and doc["metadata"]["name"] == "postgres":
            containers = doc["spec"]["template"]["spec"]["containers"]
            image = next(c["image"] for c in containers if c["name"] == "postgres")
            return _major(image, "k8s/base/postgres.yaml")
    raise AssertionError("k8s/base/postgres.yaml has no StatefulSet named postgres")


def _backup_image_major() -> str:
    path = REPO_ROOT / "backend" / "Dockerfile.backup"
    from_lines = [line.split()[1] for line in path.read_text(encoding="utf-8").splitlines() if line.startswith("FROM ")]
    assert len(from_lines) == 1, f"backend/Dockerfile.backup: expected one FROM line, found {from_lines}"
    return _major(from_lines[0], "backend/Dockerfile.backup")


def _compose_major() -> str:
    path = REPO_ROOT / "docker-compose.yml"
    image = yaml.safe_load(path.read_text(encoding="utf-8"))["services"]["postgres"]["image"]
    return _major(image, "docker-compose.yml")


class TestPostgresVersionParity:
    def test_backup_image_matches_the_production_database(self):
        db, backup = _k8s_database_major(), _backup_image_major()
        assert backup == db, (
            f"backend/Dockerfile.backup is on Postgres {backup} but the production database "
            f"(k8s/base/postgres.yaml) is on {db}. Backups taken or restored with mismatched "
            "tools fail. Move both together: docs/ops/postgres-major-upgrade.md."
        )

    def test_local_development_matches_the_production_database(self):
        db, compose = _k8s_database_major(), _compose_major()
        assert compose == db, (
            f"docker-compose.yml runs Postgres {compose} but production (k8s/base/postgres.yaml) "
            f"runs {db}. Keep local development on the production major."
        )

    def test_major_parser_reads_the_tag_forms_in_use(self):
        assert _major("postgres:18-alpine", "t") == "18"
        assert _major("postgres:18", "t") == "18"
        assert _major("postgres:18.7-alpine3.24", "t") == "18"
