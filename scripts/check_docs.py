#!/usr/bin/env python3
"""文档一致性检查：相对链接有效性 + README 目录篇数与实际文件数一致。

用法: python3 scripts/check_docs.py
退出码: 0 全部通过；1 发现失效链接或篇数不一致。
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def check_links() -> list[str]:
    errors = []
    files = list(ROOT.glob("doc/**/*.md")) + [ROOT / "README.md"]
    for md in files:
        text = md.read_text(errors="replace")
        for m in re.finditer(r"\]\(([^)#\s]+)(?:#[^)]*)?\)", text):
            link = m.group(1)
            if link.startswith(("http://", "https://", "mailto:")):
                continue
            if not (md.parent / link).resolve().exists():
                errors.append(f"{md.relative_to(ROOT)} -> {link} (不存在)")
    return errors


README_ROW = re.compile(
    r"^\|\s*`([0-9]{2}-[a-z-]+)/`\s*\|[^|]*\|\s*(\d+)\s*\|"
)
DOC_INDEX_ROW = re.compile(
    r"^\|\s*\[([0-9]{2}-[a-z-]+)\]\(\./([^)]+)/\)\s*\|[^|]*\|\s*(\d+)\s*\|"
)


def actual_count(dirname: str) -> int:
    return len(list((ROOT / "doc" / dirname).glob("*.md")))


def check_counts() -> list[str]:
    errors = []

    def verify(path: Path, regex, name_group: int, count_group: int, label: str):
        for line in path.read_text(errors="replace").splitlines():
            m = regex.match(line)
            if not m:
                continue
            dirname = m.group(name_group)
            claimed = int(m.group(count_group))
            actual = actual_count(dirname)
            if claimed != actual:
                errors.append(
                    f"{path.relative_to(ROOT)}: {dirname} 标称 {claimed} 篇，实际 {actual} 篇"
                )

    verify(ROOT / "README.md", README_ROW, 1, 2, "README")
    verify(ROOT / "doc/README.md", DOC_INDEX_ROW, 2, 3, "doc/README")
    return errors


def main() -> int:
    errors = check_links() + check_counts()
    if errors:
        print("文档检查失败：")
        for e in errors:
            print(f"  - {e}")
        return 1
    print("文档检查通过：链接有效，目录篇数一致")
    return 0


if __name__ == "__main__":
    sys.exit(main())
