import os
from pathlib import Path

from app.executor.local import _collect_public_php


def test_collect_public_php_does_not_walk_the_rest_of_the_site(tmp_path, monkeypatch):
    (tmp_path / "app" / "Http").mkdir(parents=True)
    (tmp_path / "app" / "Http" / "secret.php").write_text("<?php", encoding="utf-8")
    (tmp_path / "thinkphp" / "library").mkdir(parents=True)
    (tmp_path / "thinkphp" / "library" / "x.php").write_text("<?php", encoding="utf-8")
    (tmp_path / "public" / "uploads").mkdir(parents=True)
    (tmp_path / "public" / "index.php").write_text("<?php echo 1;\n", encoding="utf-8")
    (tmp_path / "public" / "uploads" / "a.php").write_text("<?php echo 2;\n", encoding="utf-8")
    (tmp_path / "public" / "readme.txt").write_text("hi", encoding="utf-8")

    visited = []
    real_walk = os.walk

    def recording_walk(root, *args, **kwargs):
        for item in real_walk(root, *args, **kwargs):
            visited.append(item[0])
            yield item

    monkeypatch.setattr("app.executor.local.os.walk", recording_walk)

    scanned, findings, truncated = _collect_public_php([str(tmp_path)])

    paths = {item["file_path"] for item in findings}
    assert str(tmp_path / "public" / "index.php") in paths
    assert str(tmp_path / "public" / "uploads" / "a.php") in paths
    assert str(tmp_path / "app" / "Http" / "secret.php") not in paths
    assert scanned == 3
    assert truncated is False
    assert visited
    for dirpath in visited:
        path = Path(dirpath)
        assert path == tmp_path or "public" in path.parts
        assert "app" not in path.parts
        assert "thinkphp" not in path.parts


def test_collect_public_php_scans_a_root_that_is_already_public(tmp_path):
    public = tmp_path / "public"
    public.mkdir()
    (public / "index.php").write_text("<?php echo 1;\n", encoding="utf-8")

    _scanned, findings, truncated = _collect_public_php([str(public)])

    assert [item["file_path"] for item in findings] == [str(public / "index.php")]
    assert truncated is False
