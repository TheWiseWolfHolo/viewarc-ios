#!/usr/bin/env python3
"""Zero-cost local static gate enforcing ViewArc structural invariants and historical bug guards."""

from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ERRORS: list[str] = []
WARNINGS: list[str] = []


def fail(check: str, detail: str) -> None:
    ERRORS.append(f"[{check}] {detail}")


def warn(check: str, detail: str) -> None:
    WARNINGS.append(f"[{check}] {detail}")


def iter_files(base: Path, suffixes: tuple[str, ...]) -> list[Path]:
    if not base.exists():
        return []
    return sorted(
        p for p in base.rglob("*")
        if p.is_file() and p.suffix in suffixes and ".build" not in p.parts
    )


def strip_comments_and_strings(text: str, is_swift: bool = True) -> str:
    """Replace comments and string literals with spaces while preserving line structure."""
    out: list[str] = []
    i = 0
    n = len(text)
    block_depth = 0
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if block_depth > 0:
            if ch == "/" and nxt == "*" and is_swift:
                block_depth += 1
                out.append("  ")
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                out.append("  ")
                i += 2
            else:
                out.append("\n" if ch == "\n" else " ")
                i += 1
            continue
        if ch == "/" and nxt == "/":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and nxt == "*":
            block_depth = 1
            out.append("  ")
            i += 2
            continue
        if is_swift and ch == "#":
            hashes = 0
            while i + hashes < n and text[i + hashes] == "#":
                hashes += 1
            if i + hashes < n and text[i + hashes] == '"':
                is_multiline = text[i + hashes : i + hashes + 3] == '"""'
                delim_len = 3 if is_multiline else 1
                i += hashes + delim_len
                out.append(" " * (hashes + delim_len))
                end_tok = ('"""' if is_multiline else '"') + ("#" * hashes)
                while i < n:
                    if text.startswith(end_tok, i):
                        out.append(" " * len(end_tok))
                        i += len(end_tok)
                        break
                    out.append("\n" if text[i] == "\n" else " ")
                    i += 1
                continue
        if ch == '"':
            is_multiline = is_swift and text[i : i + 3] == '"""'
            if is_multiline:
                i += 3
                out.append("   ")
                while i < n:
                    if text[i : i + 3] == '"""':
                        out.append("   ")
                        i += 3
                        break
                    if text[i] == "\\" and i + 1 < n:
                        out.append("\n" if text[i + 1] == "\n" else "  ")
                        i += 2
                        continue
                    out.append("\n" if text[i] == "\n" else " ")
                    i += 1
                continue
            i += 1
            out.append(" ")
            interp_depth = 0
            while i < n:
                c = text[i]
                if interp_depth > 0:
                    if c == "(":
                        interp_depth += 1
                    elif c == ")":
                        interp_depth -= 1
                    out.append("\n" if c == "\n" else " ")
                    i += 1
                    continue
                if c == "\\":
                    if is_swift and i + 1 < n and text[i + 1] == "(":
                        interp_depth = 1
                        out.append("  ")
                        i += 2
                        continue
                    out.append("  ")
                    i += 2
                    continue
                if c == '"':
                    out.append(" ")
                    i += 1
                    break
                if c == "\n":
                    out.append("\n")
                    i += 1
                    break
                out.append(" ")
                i += 1
            continue
        if not is_swift and ch == "'":
            i += 1
            out.append(" ")
            while i < n:
                if text[i] == "\\":
                    out.append("  ")
                    i += 2
                    continue
                if text[i] == "'":
                    out.append(" ")
                    i += 1
                    break
                out.append("\n" if text[i] == "\n" else " ")
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def check_removed_tokens() -> None:
    banned = re.compile(r"\b(surfaceGlassTint|artworkGloss|glassGloss|surfaceElevated)\b")
    for path in iter_files(ROOT / "ViewArc", (".swift",)):
        text = path.read_text(encoding="utf-8")
        for idx, line in enumerate(text.splitlines(), 1):
            if banned.search(line):
                fail("removed-token", f"{path.relative_to(ROOT)}:{idx}: {line.strip()}")


def check_no_byte_by_byte_http() -> None:
    pattern = re.compile(r"for\s+try\s+await\s+\w+\s+in\s+\w*bytes\b")
    for folder in (ROOT / "ViewArc", ROOT / "Packages" / "ViewArcCore" / "Sources"):
        for path in iter_files(folder, (".swift",)):
            text = path.read_text(encoding="utf-8")
            for idx, line in enumerate(text.splitlines(), 1):
                if pattern.search(line):
                    fail("byte-http-loop", f"{path.relative_to(ROOT)}:{idx}: {line.strip()}")


def check_timeline_store_corruption_guard() -> None:
    path = ROOT / "Packages/ViewArcCore/Sources/ViewArcPlaybackCore/AITranslationTimelineStore.swift"
    text = path.read_text(encoding="utf-8")
    if re.search(r"try\?\s+load\(", text):
        fail("timeline-wipe", f"{path.relative_to(ROOT)} swallows load() failure via try?")


def check_no_force_unwrapped_base_address() -> None:
    pattern = re.compile(r"\.baseAddress!")
    for folder in (ROOT / "ViewArc", ROOT / "Packages" / "ViewArcCore" / "Sources"):
        for path in iter_files(folder, (".swift",)):
            text = path.read_text(encoding="utf-8")
            for idx, line in enumerate(text.splitlines(), 1):
                if pattern.search(line):
                    fail("force-baseAddress", f"{path.relative_to(ROOT)}:{idx}: {line.strip()}")


def check_ios26_availability_guards() -> None:
    for path in iter_files(ROOT / "ViewArc", (".swift",)):
        lines = path.read_text(encoding="utf-8").splitlines()
        for idx, line in enumerate(lines):
            if ".effectiveGeometry" in line:
                window = "\n".join(lines[max(0, idx - 5) : idx + 1])
                if "#available(iOS 26" not in window:
                    fail("ios26-guard", f"{path.relative_to(ROOT)}:{idx + 1}: unguarded effectiveGeometry")


def check_shader_and_uniform_parity() -> None:
    glsl_path = ROOT / "ViewArc/VR/PanoramaGPU.glsl"
    mpv_surface_path = ROOT / "ViewArc/Playback/MPVPlaybackSurface.swift"
    metal_path = ROOT / "ViewArc/VR/Panorama.metal"
    renderer_path = ROOT / "ViewArc/VR/DirectMetalVRRenderer.swift"

    glsl_params = set(re.findall(r"^//!PARAM\s+([a-zA-Z0-9_]+)", glsl_path.read_text(encoding="utf-8"), re.M))
    surface_text = mpv_surface_path.read_text(encoding="utf-8")
    swift_keys = set(re.findall(r'"(viewarc_[a-zA-Z0-9_]+)"', surface_text))
    if glsl_params != swift_keys:
        missing_in_swift = sorted(glsl_params - swift_keys)
        missing_in_glsl = sorted(swift_keys - glsl_params)
        fail(
            "glsl-param-parity",
            f"GLSL/Swift key mismatch: missing_in_swift={missing_in_swift}, missing_in_glsl={missing_in_glsl}",
        )

    metal_text = metal_path.read_text(encoding="utf-8")
    m = re.search(r"struct\s+PanoramaUniforms\s*\{(.*?)\};", metal_text, re.S)
    if not m:
        fail("metal-uniforms", "Could not locate struct PanoramaUniforms in Panorama.metal")
    else:
        body_after = metal_text[m.end() :]
        metal_fields: list[str] = []
        for raw_line in m.group(1).splitlines():
            line = re.sub(r"//.*", "", raw_line).strip()
            if not line:
                continue
            fm = re.match(r"[a-zA-Z0-9_]+\s+([a-zA-Z0-9_]+)\s*;", line)
            if fm:
                field = fm.group(1)
                metal_fields.append(field)
                if not field.startswith("pad") and not re.search(rf"\b{re.escape(field)}\b", body_after):
                    fail("metal-dead-uniform", f"PanoramaUniforms.{field} is never referenced in Panorama.metal")

        renderer_text = renderer_path.read_text(encoding="utf-8")
        rm = re.search(r"struct\s+PanoramaUniforms\s*\{(.*?)\n\s*\}", renderer_text, re.S)
        if rm:
            swift_fields = re.findall(r"\b(?:var|let)\s+([a-zA-Z0-9_]+)\s*[:=]", rm.group(1))
            if swift_fields != metal_fields:
                fail(
                    "metal-swift-uniform-order",
                    f"PanoramaUniforms field order mismatch: swift={swift_fields} metal={metal_fields}",
                )


def check_ui_layout_invariants() -> None:
    for folder in (ROOT / "ViewArc/Design", ROOT / "ViewArc/Library", ROOT / "ViewArc/App"):
        for path in iter_files(folder, (".swift",)):
            lines = path.read_text(encoding="utf-8").splitlines()
            for idx, line in enumerate(lines, 1):
                if "userInterfaceIdiom == .pad" in line:
                    if path.name == "PlayerScreen.swift" and "portraitUpsideDown" in line:
                        continue
                    fail("pad-idiom-ui", f"{path.relative_to(ROOT)}:{idx}: use horizontalSizeClass/ArcLayout instead of .pad idiom")

    for rel, struct_name in (
        ("ViewArc/Design/ArcStyle.swift", "MediaArtwork"),
        ("ViewArc/Library/CastShelf.swift", "PersonPortrait"),
    ):
        text = (ROOT / rel).read_text(encoding="utf-8")
        m = re.search(rf"struct\s+{struct_name}\b.*?(?=\nstruct\s|\Z)", text, re.S)
        if m and "GeometryReader" in m.group(0):
            fail("card-geometry-reader", f"{rel}: {struct_name} must not use GeometryReader")


def check_app_icon() -> None:
    icon_path = ROOT / "ViewArc/Assets.xcassets/AppIcon.appiconset/ViewArc.png"
    if not icon_path.exists():
        fail("app-icon", f"Missing {icon_path.relative_to(ROOT)}")
        return
    try:
        from PIL import Image

        with Image.open(icon_path) as img:
            if img.size != (1024, 1024):
                fail("app-icon", f"Expected 1024x1024, got {img.size}")
            if img.mode != "RGB":
                fail("app-icon", f"Expected opaque RGB PNG without alpha, got mode={img.mode}")
    except ImportError:
        warn("app-icon", "Pillow not installed; skipped PNG pixel inspection")


def check_package_pin_and_scripts() -> None:
    lock = ROOT / "ViewArc.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    data = json.loads(lock.read_text(encoding="utf-8"))
    mpv_pins = [p for p in data.get("pins", []) if str(p.get("identity", "")).lower() == "mpvkit"]
    if len(mpv_pins) != 1:
        fail("package-resolved", f"Expected exactly 1 mpvkit pin, found {len(mpv_pins)}")
    for script_name in ("scripts/package-unsigned-ipa.sh", "scripts/check-macos.sh"):
        script_text = (ROOT / script_name).read_text(encoding="utf-8")
        if "pins.0.state.revision" in script_text:
            fail("brittle-pin-index", f"{script_name} still hardcodes pins.0.state.revision")


def check_no_auth_query_leaks() -> None:
    pattern = re.compile(r'URLQueryItem\s*\(\s*name:\s*"(api_key|Token|X-Emby-Token)"', re.I)
    for folder in (ROOT / "ViewArc", ROOT / "Packages" / "ViewArcCore" / "Sources"):
        for path in iter_files(folder, (".swift",)):
            text = path.read_text(encoding="utf-8")
            for idx, line in enumerate(text.splitlines(), 1):
                if pattern.search(line):
                    fail("auth-query-leak", f"{path.relative_to(ROOT)}:{idx}: {line.strip()}")


def check_bracket_balance() -> None:
    pairs = {"(": ")", "[": "]", "{": "}"}
    closers = {")": "(", "]": "[", "}": "{"}
    targets = (
        iter_files(ROOT / "ViewArc", (".swift", ".m", ".metal", ".glsl"))
        + iter_files(ROOT / "Packages" / "ViewArcCore", (".swift",))
        + iter_files(ROOT / "Tests", (".swift",))
    )
    for path in targets:
        raw = path.read_text(encoding="utf-8")
        cleaned = strip_comments_and_strings(raw, is_swift=(path.suffix == ".swift"))
        stack: list[tuple[str, int]] = []
        line_no = 1
        for ch in cleaned:
            if ch == "\n":
                line_no += 1
            elif ch in pairs:
                stack.append((ch, line_no))
            elif ch in closers:
                if not stack or stack[-1][0] != closers[ch]:
                    fail("bracket-balance", f"{path.relative_to(ROOT)}:{line_no}: unmatched '{ch}'")
                    break
                stack.pop()
        else:
            if stack:
                opener, opener_line = stack[-1]
                fail("bracket-balance", f"{path.relative_to(ROOT)}:{opener_line}: unclosed '{opener}'")


def check_git_diff_whitespace() -> None:
    res = subprocess.run(["git", "diff", "--check"], cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        fail("git-diff-check", res.stdout.strip() or res.stderr.strip())


def main() -> int:
    check_removed_tokens()
    check_no_byte_by_byte_http()
    check_timeline_store_corruption_guard()
    check_no_force_unwrapped_base_address()
    check_ios26_availability_guards()
    check_shader_and_uniform_parity()
    check_ui_layout_invariants()
    check_app_icon()
    check_package_pin_and_scripts()
    check_no_auth_query_leaks()
    check_bracket_balance()
    check_git_diff_whitespace()

    for item in WARNINGS:
        print(f"WARN  {item}")
    for item in ERRORS:
        print(f"FAIL  {item}")

    if ERRORS:
        print(f"\nstatic-audit: {len(ERRORS)} failure(s), {len(WARNINGS)} warning(s)")
        return 1
    print(f"static-audit: ALL CHECKS PASSED ({len(WARNINGS)} warning(s))")
    return 0


if __name__ == "__main__":
    sys.exit(main())
