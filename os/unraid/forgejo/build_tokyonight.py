#!/usr/bin/env python3
"""Generate Tokyo Night themes for Forgejo 15 from Forgejo's own base themes.

Derives from theme-forgejo-{dark,light}.css rather than porting a community
theme, so every variable Forgejo defines is defined here too -- the coverage
gap that leaves Gitea-targeted themes with an unstyled CI log console cannot
occur by construction.

Inputs (siblings of this script):
  themes/theme-forgejo-dark.css, themes/theme-forgejo-light.css
      pulled from a live instance: /assets/css/theme-forgejo-{dark,light}.css
  tn/lua-{night,storm,moon,day}.lua
      resolved palettes from folke/tokyonight.nvim extras/lua/

Output: dist-tn/theme-tokyonight-{night,storm,moon,day,auto}.css
"""
import re
import sys
from pathlib import Path

HERE = Path(__file__).parent
BASES = HERE / "themes"
TN = HERE / "tn"
OUT = HERE / "dist-tn"

# ---------------------------------------------------------------- color math

def hex2rgb(h):
    h = h.lstrip("#")
    if len(h) == 3:
        h = "".join(c * 2 for c in h)
    if len(h) == 8:            # #rrggbbaa
        return tuple(int(h[i:i + 2], 16) / 255 for i in (0, 2, 4)), h[6:8]
    if len(h) != 6:
        raise ValueError(f"bad hex {h!r}")
    return tuple(int(h[i:i + 2], 16) / 255 for i in (0, 2, 4)), None


def _srgb_lin(c):
    return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4


def _lin_srgb(c):
    return 12.92 * c if c <= 0.0031308 else 1.055 * c ** (1 / 2.4) - 0.055


def rgb2oklab(rgb):
    r, g, b = (_srgb_lin(c) for c in rgb)
    l = (0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b) ** (1 / 3)
    m = (0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b) ** (1 / 3)
    s = (0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b) ** (1 / 3)
    return (
        0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
        1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
        0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
    )


def oklab2rgb(lab):
    L, a, bb = lab
    l = (L + 0.3963377774 * a + 0.2158037573 * bb) ** 3
    m = (L - 0.1055613458 * a - 0.0638541728 * bb) ** 3
    s = (L - 0.0894841775 * a - 1.2914855480 * bb) ** 3
    r = +4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s
    g = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s
    b = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
    return tuple(min(1.0, max(0.0, _lin_srgb(c))) for c in (r, g, b))


def rgb2hex(rgb, alpha=None):
    out = "#" + "".join(f"{round(c * 255):02x}" for c in rgb)
    return out + alpha if alpha else out


def lightness(h):
    rgb, _ = hex2rgb(h)
    return rgb2oklab(rgb)[0]


def shift_lightness(h, delta):
    """Recolor h to sit `delta` OKLab-lightness away, keeping hue and chroma."""
    rgb, alpha = hex2rgb(h)
    L, a, b = rgb2oklab(rgb)
    return rgb2hex(oklab2rgb((min(1.0, max(0.0, L + delta)), a, b)), alpha)


def set_lightness(h, want, tol=0.004):
    """Recolor h to exactly `want` lightness, keeping hue, giving up chroma only
    as far as the sRGB gamut demands.

    Holding a,b fixed while pushing L to an extreme drives channels out of gamut;
    the clamp in oklab2rgb then silently lands somewhere else (a requested .84
    came back .75). Bisecting on a chroma scale finds the most saturated colour
    that actually *reaches* the requested lightness.
    """
    rgb, alpha = hex2rgb(h)
    _, a, b = rgb2oklab(rgb)
    lo, hi = 0.0, 1.0
    for _ in range(24):
        k = (lo + hi) / 2
        got = rgb2oklab(oklab2rgb((want, a * k, b * k)))[0]
        if abs(got - want) <= tol:
            lo = k                      # in gamut -- try holding more chroma
        else:
            hi = k
    return rgb2hex(oklab2rgb((want, a * lo, b * lo)), alpha)


def mix(h1, h2, t):
    """Interpolate in OKLab. t=0 -> h1, t=1 -> h2."""
    (r1, _), (r2, _) = hex2rgb(h1), hex2rgb(h2)
    l1, l2 = rgb2oklab(r1), rgb2oklab(r2)
    return rgb2hex(oklab2rgb(tuple(a + (b - a) * t for a, b in zip(l1, l2))))


def tint(body, hue, delta):
    """Tint `body` toward `hue` until it sits `delta` lightness from body.

    Dark themes lift their diff/status fills above the page; light themes drop
    them below, and far more subtly. Taking `delta` from the base theme keeps
    both polarities at Forgejo's own intensity instead of a guessed ratio, and
    then pushes past a pure blend if the hue alone cannot reach the target.
    """
    want = lightness(body) + delta
    # Move the HUE to the target lightness rather than blending the body toward
    # it. Blending is what a dark theme's small lift happens to look like, but on
    # a light page a -0.04 nudge lands almost entirely on the body and the fill
    # comes out grey -- Forgejo's own light theme uses pale-but-saturated tints
    # (#dcfce7, #fee2e2), which is what shifting the hue's lightness produces.
    return set_lightness(hue, want)


# ------------------------------------------------------------------- parsing

DECL = re.compile(r"(--[A-Za-z0-9_-]+)\s*:\s*([^;{}]+)")
LUA_KV = re.compile(r'^\s*(\w+)\s*=\s*"(#[0-9a-fA-F]{6})"', re.M)


def load_palette(style):
    """Top-level colour keys from the resolved tokyonight lua dump."""
    text = (TN / f"lua-{style}.lua").read_text()
    text = text[: text.index("\n}")] if "\n}" in text else text
    pal = dict(LUA_KV.findall(text))
    for need in ("bg", "bg_dark", "bg_dark1", "fg", "fg_dark", "fg_gutter",
                 "dark3", "dark5", "comment", "blue", "green", "red",
                 "yellow", "orange", "magenta", "purple", "cyan", "teal"):
        if need not in pal:
            sys.exit(f"FATAL: palette {style} missing key {need}")
    return pal


def resolve(decls, name, depth=0):
    """Follow var(--x) chains in a declaration table down to a literal."""
    v = decls.get(name, "").strip()
    m = re.fullmatch(r"var\((--[A-Za-z0-9_-]+)\)", v)
    if m and depth < 10:
        return resolve(decls, m.group(1), depth + 1)
    return v


def split_base(polarity):
    """-> (prefix, root_decls, suffix). Prefix holds chroma/CodeMirror rules."""
    text = (BASES / f"theme-forgejo-{polarity}.css").read_text()
    i = text.index(":root{")
    j = text.index("}", i)
    return text[:i], dict(DECL.findall(text[i:j])), text[j + 1:]


# -------------------------------------------------------------- neutral ramp

STEEL = [900, 850, 800, 750, 700, 650, 600, 550, 500, 450, 400, 350, 300, 250, 200, 150, 100]
ZINC = [50, 100, 150, 200, 250, 300, 350, 400, 450, 500, 550, 600, 650, 700, 750, 800, 850, 900]


def build_ramp(stops, anchors):
    """anchors: {stop: hex}, monotonic along `stops`. Gaps filled in OKLab."""
    known = sorted((stops.index(s), c) for s, c in anchors.items())
    out = {}
    for idx, stop in enumerate(stops):
        lo = max((k for k in known if k[0] <= idx), default=known[0])
        hi = min((k for k in known if k[0] >= idx), default=known[-1])
        if lo[0] == hi[0]:
            out[stop] = lo[1]
        else:
            out[stop] = mix(lo[1], hi[1], (idx - lo[0]) / (hi[0] - lo[0]))
    return out


def dark_ramp(p):
    # steel-900 darkest -> steel-100 lightest.
    # Forgejo steps ~.03 lightness per half-stop around the body (800 .23,
    # 750 .26, 700 .29). Anchoring 700 at fg_gutter (.36) overshot and made box
    # headers wash out, so bg_highlight takes 750 and fg_gutter drops to 650.
    return build_ramp(STEEL, {
        900: p["bg_dark1"], 850: p["bg_dark"], 800: p["bg"],
        750: p.get("bg_highlight", p["bg"]), 650: p["fg_gutter"],
        600: p.get("terminal_black", p["dark3"]), 500: p["dark3"],
        400: p["dark5"], 250: p["fg_dark"], 100: p["fg"],
    })


def light_ramp(p):
    # zinc-50 lightest -> zinc-900 darkest.
    # zinc-50 sits just below bg because Forgejo's light theme paints the page
    # lighter than the boxes on it (body #fff > box #fafafa > header #f4f4f5);
    # anchoring zinc-50 at bg itself would flip that hierarchy. The dark end runs
    # past fg -- fg is body-text weight, but zinc-800/900 back high-emphasis text
    # and label fills, and stopping at fg (L=.51) leaves those washed out.
    return build_ramp(ZINC, {
        50: mix(p["bg"], p["bg_dark"], 0.35),
        100: p["bg_dark"], 200: p["bg_dark1"], 400: p["dark3"],
        600: p["dark5"], 700: p["fg"], 900: shift_lightness(p["fg"], -0.22),
    })


# ------------------------------------------------------- semantic hue mapping

# Forgejo hue family -> tokyonight palette key. The family's own base value in
# the Forgejo theme is the anchor; every --color-<hue>-{light,dark-N} keeps its
# lightness offset from that anchor, so ladder direction survives both polarities.
HUES = {
    "red": "red", "orange": "orange", "yellow": "yellow", "olive": "green",
    "green": "green", "teal": "teal", "blue": "blue", "violet": "purple",
    "purple": "magenta", "pink": "magenta2", "brown": "orange", "gold": "yellow",
}

ANSI = [
    ("black", "color0"), ("red", "color1"), ("green", "color2"),
    ("yellow", "color3"), ("blue", "color4"), ("magenta", "color5"),
    ("cyan", "color6"), ("white", "color7"), ("bright-black", "color8"),
    ("bright-red", "color9"), ("bright-green", "color10"),
    ("bright-yellow", "color11"), ("bright-blue", "color12"),
    ("bright-magenta", "color13"), ("bright-cyan", "color14"),
    ("bright-white", "color15"),
]


def load_ansi(style):
    text = (TN / f"kitty-{style}.conf").read_text()
    return dict(re.findall(r"^(color\d+)\s+(#[0-9a-fA-F]{6})", text, re.M))


def build_vars(base_decls, p, ansi, is_dark):
    """Return {var: new_value} overrides for the :root block."""
    out = {}
    ramp = dark_ramp(p) if is_dark else light_ramp(p)
    prefix = "steel" if is_dark else "zinc"
    for stop, col in ramp.items():
        out[f"--{prefix}-{stop}"] = col

    def base_hex(name):
        v = base_decls.get(name, "").strip()
        return v if v.startswith("#") else None

    # hue families: reapply each rung's lightness offset onto the TN hue
    for fam, key in HUES.items():
        anchor = base_hex(f"--color-{fam}")
        target = p.get(key)
        if not anchor or not target:
            continue
        aL = lightness(anchor)
        out[f"--color-{fam}"] = target
        for var, val in base_decls.items():
            m = re.fullmatch(rf"--color-{fam}-(light|dark-\d+|light-\d+|badge.*)", var)
            if not m or not val.strip().startswith("#"):
                continue
            out[var] = shift_lightness(target, lightness(val.strip()) - aL)

    # primary / accent
    blue = p["blue"]
    anchor = base_hex("--color-primary")
    if anchor:
        aL = lightness(anchor)
        out["--color-primary"] = blue
        for var, val in base_decls.items():
            if not re.fullmatch(r"--color-primary-(dark|light)-\d+", var):
                continue
            v = val.strip()
            if v.startswith("#"):
                out[var] = shift_lightness(blue, lightness(v) - aL)
        for var, val in base_decls.items():
            m = re.fullmatch(r"--color-primary-alpha-(\d+)", var)
            if m and val.strip().startswith("#"):
                out[var] = blue + val.strip()[7:]  # carry the alpha byte
    out["--color-primary-contrast"] = p["bg_dark1"] if is_dark else "#ffffff"
    out["--color-accent"] = p["cyan"]
    out["--color-small-accent"] = p["blue7"] if "blue7" in p else p["dark5"]
    out["--color-highlight-fg"] = p["cyan"]

    # console + ANSI: the CI log viewer
    out["--color-console-fg"] = p["fg"]
    out["--color-console-fg-subtle"] = p["comment"]
    out["--color-console-bg"] = p["bg_dark"] if is_dark else p["bg"]
    out["--color-console-border"] = p["fg_gutter"]
    out["--color-console-hover-bg"] = p["bg_highlight"]
    out["--color-console-active-bg"] = p.get("terminal_black", p["dark3"])
    out["--color-console-menu-bg"] = p["bg_dark1"] if is_dark else p["bg_dark"]
    out["--color-console-menu-border"] = p["fg_gutter"]
    for name, key in ANSI:
        if key in ansi:
            out[f"--color-ansi-{name}"] = ansi[key]

    # diffs and status banners: hue from the palette, intensity from the base
    git_add = p.get("git_add", p["green"])
    git_del = p.get("git_delete", p["red"])
    git_chg = p.get("git_change", p["blue"])
    body = p["bg"]          # the page is the palette's bg in both polarities
    base_body = resolve(base_decls, "--color-body")
    base_L = lightness(base_body)

    def like_base(var, hue, fallback):
        """Match this var's lightness offset from body in the base theme."""
        v = base_hex(var)
        return tint(body, hue, (lightness(v) - base_L) if v else fallback)

    for var, hue in (
        ("--color-diff-added-word-bg", git_add),
        ("--color-diff-removed-word-bg", git_del),
        ("--color-diff-added-row-bg", git_add),
        ("--color-diff-removed-row-bg", git_del),
        ("--color-diff-moved-row-bg", git_chg),
        ("--color-diff-added-row-border", git_add),
        ("--color-diff-removed-row-border", git_del),
        ("--color-diff-moved-row-border", git_chg),
    ):
        out[var] = like_base(var, hue, 0.09 if is_dark else -0.04)

    # Row fills are exactly what upstream's `diff` table specifies, so prefer it
    # over the derived tint. (The two agree closely -- day derived #bccbd9 vs
    # upstream #b7ced5 -- which is the check that the derivation is sane.)
    for var, key in (("--color-diff-added-row-bg", "diff_add"),
                     ("--color-diff-removed-row-bg", "diff_delete"),
                     ("--color-diff-moved-row-bg", "diff_change")):
        if key in p:
            out[var] = p[key]

    for name, key in (("error", "red"), ("success", "green"),
                      ("warning", "yellow"), ("info", "blue")):
        col = p[key]
        out[f"--color-{name}-bg"] = like_base(f"--color-{name}-bg", col,
                                              0.14 if is_dark else -0.04)
        out[f"--color-{name}-border"] = like_base(f"--color-{name}-border", col,
                                                  0.22 if is_dark else -0.15)
        out[f"--color-{name}-text"] = like_base(f"--color-{name}-text", col,
                                                0.55 if is_dark else -0.55)
    out["--color-error-bg-active"] = like_base("--color-error-bg-active", p["red"],
                                               0.20 if is_dark else -0.10)
    out["--color-error-bg-hover"] = like_base("--color-error-bg-hover", p["red"],
                                              0.17 if is_dark else -0.08)

    # surfaces Forgejo pins to literals rather than the neutral ramp
    out["--color-body"] = body
    out["--color-text"] = p["fg"]
    # High-emphasis text pushes further from the page than --color-text does:
    # brighter on a dark theme, darker on a light one.
    out["--color-text-dark"] = "#ffffff" if is_dark else set_lightness(p["fg"], 0.28)
    out["--color-selection-bg"] = p["blue"]
    out["--color-selection-fg"] = p["bg_dark1"] if is_dark else "#ffffff"
    out["--color-overlay-backdrop"] = p["bg_dark1"] + ("c0" if is_dark else "80")
    out["--color-tooltip-bg"] = p["bg_dark1"] + "f0"
    out["--color-tooltip-text"] = p["fg"]
    out["--color-indicator-idle"] = p["green"]
    out["--color-indicator-idle-20"] = p["green"] + "33"
    out["--color-indicator-active"] = p["blue"]
    out["--color-indicator-active-20"] = p["blue"] + "33"
    out["--color-indicator-offline"] = p["dark5"]
    out["--color-indicator-offline-20"] = p["dark5"] + "33"
    out["--checkerboard-color-1"] = mix(body, p["fg"], 0.14)
    out["--checkerboard-color-2"] = mix(body, p["fg"], 0.07)

    return out


# ------------------------------------------------------------------- syntax

# chroma (Pygments) token class -> palette key, per Tokyo Night's own semantics
CHROMA = {
    "c": "comment", "c1": "comment", "ch": "comment", "cm": "comment",
    "cs": "comment", "cp": "cyan", "cpf": "green", "go": "fg_dark",
    "k": "magenta", "kd": "magenta", "kn": "magenta", "kr": "magenta",
    "kp": "magenta", "ow": "magenta", "ne": "magenta", "nl": "magenta",
    "kc": "orange", "kt": "blue1", "nc": "blue1",
    "m": "orange", "mb": "orange", "mf": "orange", "mh": "orange",
    "mi": "orange", "mo": "orange", "il": "orange", "no": "orange",
    "ni": "orange", "ss": "orange", "bp": "orange",
    "s": "green", "s1": "green", "s2": "green", "sb": "green",
    "sd": "green", "sh": "green", "sx": "green", "sc": "green",
    "sa": "magenta", "se": "magenta", "si": "blue5", "sr": "green1",
    "n": "fg", "nn": "fg", "nv": "fg", "vc": "fg", "vg": "fg",
    "vi": "fg", "nx": "fg",
    "na": "blue", "nf": "blue", "nb": "cyan", "nd": "cyan",
    "nt": "red", "o": "blue5", "p": "fg_dark", "w": "fg_gutter",
    "gh": "blue", "gu": "cyan", "gp": "comment", "gs": "fg",
    "ge": "yellow", "gr": "red", "gt": "red",
}

CODEMIRROR = {
    "property": "green", "header": "blue", "quote": "comment",
    "keyword": "magenta", "atom": "orange", "number": "orange",
    "def": "fg", "variable-2": "cyan", "variable-3": "blue1",
    "comment": "comment", "string": "green", "string-2": "green1",
    "meta": "cyan", "qualifier": "cyan", "builtin": "cyan",
    "bracket": "fg_dark", "tag": "red", "attribute": "blue",
    "hr": "fg_gutter", "url": "blue5", "link": "blue5", "error": "red",
}


def syntax_block(p, is_dark):
    """Author the chroma + CodeMirror rules rather than recolouring Forgejo's."""
    def c(key):
        return p.get(key) or p["fg"]

    body = p["bg"] if is_dark else p["bg_dark"]
    rules = []
    for cls, key in sorted(CHROMA.items()):
        rules.append(f".chroma .{cls}{{color:{c(key)}}}")
    # diff rows inside code blocks carry a background, not just a colour
    rules.append(f".chroma .gd{{color:{c('red')};background-color:"
                 f"{mix(body, c('red'), 0.20)}}}")
    rules.append(f".chroma .gi{{color:{c('green')};background-color:"
                 f"{mix(body, c('green'), 0.20)}}}")
    rules.append(".chroma .ge{font-style:italic}")
    rules.append(".chroma .gs{font-weight:600}")
    for cls, key in sorted(CODEMIRROR.items()):
        rules.append(f".CodeMirror.cm-s-default .cm-{cls},"
                     f".CodeMirror.cm-s-paper .cm-{cls}{{color:{c(key)}}}")
    return "".join(rules)


def markup_rules(prefix):
    """Keep Forgejo's light/dark-mode-only image rules; drop its syntax block."""
    return "".join(re.findall(r"\.markup \[[^{]*\{[^}]*\}", prefix))


# ------------------------------------------------------------------- emit

VARIANTS = {
    "night": ("night", "dark"),
    "storm": ("storm", "dark"),
    "moon": ("moon", "dark"),
    "day": ("day", "light"),
}


def main():
    OUT.mkdir(exist_ok=True)
    results = []
    for name, (style, polarity) in VARIANTS.items():
        is_dark = polarity == "dark"
        p = load_palette(style)
        # flatten the nested git table the lua dump keeps separately
        gittext = (TN / f"lua-{style}.lua").read_text()
        for tbl in ("git", "diff"):
            gm = re.search(rf"\b{tbl} = \{{(.*?)\}}", gittext, re.S)
            if gm:
                for k, v in re.findall(r'(\w+)\s*=\s*"(#[0-9a-fA-F]{6})"', gm.group(1)):
                    p[f"{tbl}_{k}"] = v
        ansi = load_ansi(style)
        prefix, base_decls, suffix = split_base(polarity)
        overrides = build_vars(base_decls, p, ansi, is_dark)

        merged = dict(base_decls)
        merged.update(overrides)
        merged["--is-dark-theme"] = "true" if is_dark else "false"
        merged["color-scheme"] = "dark" if is_dark else "light"

        root = "".join(f"{k}:{v};" for k, v in merged.items())
        css = (
            f"/* Tokyo Night ({style}) for Forgejo 15.\n"
            f"   Generated by build_tokyonight.py from theme-forgejo-{polarity}.css\n"
            f"   + folke/tokyonight.nvim resolved palette. Every variable the base\n"
            f"   theme defines is redefined here; see the script for the mapping. */\n"
            + syntax_block(p, is_dark)
            + markup_rules(prefix)
            + f":root{{{root}}}"
            + suffix
        )
        (OUT / f"theme-tokyonight-{name}.css").write_text(css)

        missing = [v for v in base_decls if v not in merged]
        balanced = css.count("{") == css.count("}")
        ok = not missing and balanced
        results.append(ok)
        print(f"{'OK  ' if ok else 'FAIL'}  theme-tokyonight-{name:6} "
              f"{len(merged):3} vars, {len(overrides):3} recoloured, "
              f"{len(missing)} missing, braces={balanced}")

    auto = (
        '@import "./theme-tokyonight-day.css" (prefers-color-scheme: light);\n'
        '@import "./theme-tokyonight-night.css" (prefers-color-scheme: dark);\n'
    )
    (OUT / "theme-tokyonight-auto.css").write_text(auto)
    print("OK    theme-tokyonight-auto   (@import wrapper: night <-> day)")

    if not all(results):
        sys.exit(1)
    print(f"\n5 files written to {OUT}")


if __name__ == "__main__":
    main()
