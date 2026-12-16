import os
import re
import sys

INCLUDE_RE = re.compile(r'^\s*#include\s+"([^"]+)"\s*$')


def resolve_includes(text: str, include_dirs: list[str], seen: set[str]) -> str:
    out_lines = []
    for line in text.splitlines():
        m = INCLUDE_RE.match(line)
        if m:
            rel = m.group(1)
            resolved = None
            for inc in include_dirs:
                cand = os.path.join(inc, rel)
                if os.path.isfile(cand):
                    resolved = cand
                    break
            if resolved and resolved not in seen:
                seen.add(resolved)
                with open(resolved, "r", encoding="utf-8") as f:
                    out_lines.append(resolve_includes(f.read(), include_dirs, seen))
            continue
        out_lines.append(line)
    return "\n".join(out_lines) + "\n"


def fold_specializations(text: str, specs: dict[str, bool]) -> str:
    for key, val in specs.items():
        text = re.sub(
            rf"^\s*uniform\s+bool\s+{re.escape(key)}\s*=\s*(?:true|false)\s*;\s*\n?",
            "",
            text,
            flags=re.MULTILINE,
        )
        text = text.replace(key, "true" if val else "false")
    return text


def main() -> None:
    in_dir = sys.argv[1]
    out_dir = sys.argv[2]
    inc_dir = sys.argv[3]
    specs = {"use_baked_vfx_tex": True, "use_baked_vol_tex": True}
    os.makedirs(out_dir, exist_ok=True)
    for root, _, files in os.walk(in_dir):
        for fn in files:
            if not fn.endswith(".gdshader"):
                continue
            src = os.path.join(root, fn)
            rel = os.path.relpath(src, in_dir)
            dst = os.path.join(out_dir, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with open(src, "r", encoding="utf-8") as f:
                cooked = resolve_includes(f.read(), [inc_dir, os.path.dirname(src)], set())
            cooked = fold_specializations(cooked, specs)
            with open(dst, "w", encoding="utf-8") as f:
                f.write(cooked)


if __name__ == "__main__":
    main()
