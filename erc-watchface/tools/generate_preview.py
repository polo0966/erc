#!/usr/bin/env python3
"""
ERC Watch Face — promotional preview generator (Forerunner 965, 454x454 round AMOLED).

Renders a 900x900 PNG with a realistic dark Garmin Forerunner 965 bezel mockup.
All layout numbers are written in the 454x454 watch-face coordinate space used by
ERCWatchFaceView.mc, then scaled to the 900px canvas.

Run:  python3 tools/generate_preview.py
Out:  erc-watchface-preview.png
"""
import math
from PIL import Image, ImageDraw, ImageFont, ImageFilter

# ----------------------------------------------------------------------------
# Output / supersampling
# ----------------------------------------------------------------------------
FINAL = 900
SS = 2                      # render at 2x then downsample for razor sharp edges
N = FINAL * SS              # 1800

CX = N // 2
CY = N // 2

# Watch geometry (final 900 px space -> multiplied by SS)
SCREEN_R_F = 320.0          # 640 px diameter screen showing the 454 px face
BEZEL_R_F = 320.0
CASE_R_F = 378.0
K_F = SCREEN_R_F / 227.0    # 454-space unit -> final px

# ERC official palette
INK_BLACK = (10, 11, 16)        # #0A0B10
DUSTY_PEACH = (242, 184, 167)   # #F2B8A7
SAIL = (245, 241, 234)          # #F5F1EA
WARM_GREY = (153, 159, 166)     # #999FA6
TRACK = (35, 37, 45)            # #23252D

FONT_BOLD = "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf"
FONT_REG = "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf"

_font_cache = {}


def font(size_final: float, bold: bool = True):
    key = (round(size_final * SS, 2), bold)
    if key not in _font_cache:
        _font_cache[key] = ImageFont.truetype(FONT_BOLD if bold else FONT_REG, key[0])
    return _font_cache[key]


def sx(x454: float) -> float:
    """454-space x -> render px."""
    return CX + (x454 - 227.0) * K_F * SS


def sy(y454: float) -> float:
    """454-space y -> render px."""
    return CY + (y454 - 227.0) * K_F * SS


def px(v_final: float) -> float:
    """final-900 px length -> render px."""
    return v_final * SS


def lerp(a, b, t):
    return tuple(round(a[i] + (b[i] - a[i]) * t) for i in range(3))


# ----------------------------------------------------------------------------
# Text helpers
# ----------------------------------------------------------------------------
def text_width(d, text, fnt, tracking=0.0):
    w = 0.0
    for i, ch in enumerate(text):
        w += d.textlength(ch, font=fnt)
        if i < len(text) - 1:
            w += tracking
    return w


def draw_text_center(d, cx, cy, text, fnt, fill, tracking=0.0):
    """Center text horizontally around cx; vertically centered on cy (anchor lm)."""
    total = text_width(d, text, fnt, tracking)
    x = cx - total / 2.0
    for i, ch in enumerate(text):
        d.text((x, cy), ch, font=fnt, fill=fill, anchor="lm")
        x += d.textlength(ch, font=fnt) + tracking
    return total


def draw_text_left(d, x, cy, text, fnt, fill, tracking=0.0):
    cur = x
    for i, ch in enumerate(text):
        d.text((cur, cy), ch, font=fnt, fill=fill, anchor="lm")
        cur += d.textlength(ch, font=fnt) + (tracking if i < len(text) - 1 else 0.0)
    return cur


def draw_text_right(d, x_right, cy, text, fnt, fill, tracking=0.0):
    total = text_width(d, text, fnt, tracking)
    draw_text_left(d, x_right - total, cy, text, fnt, fill, tracking)


# ----------------------------------------------------------------------------
# Icon helpers
# ----------------------------------------------------------------------------
def draw_battery(d, x, cy, w, h, pct, color_outline, color_fill):
    """Battery outline + percentage fill. x = left edge, cy = vertical centre."""
    top = cy - h / 2.0
    pen = max(2, round(1.4 * K_F * SS))
    rad = h / 4.0
    d.rounded_rectangle([x, top, x + w, top + h], radius=rad, outline=color_outline, width=pen)
    # nub
    d.rectangle([x + w + pen * 0.6, cy - h * 0.24, x + w + pen * 2.2, cy + h * 0.24], fill=color_outline)
    # fill
    inner_x0 = x + pen + 2
    inner_x1 = x + w - pen - 2
    inner_w = inner_x1 - inner_x0
    fw = inner_w * max(0.0, min(pct, 100)) / 100.0
    if fw > 0:
        d.rounded_rectangle(
            [inner_x0, top + pen + 2, inner_x0 + fw, top + h - pen - 2],
            radius=max(1, rad - pen),
            fill=color_fill,
        )


def draw_heart(d, cx, cy, size, fill):
    """Vector heart: two circles + triangle."""
    r = size / 4.0
    top_cy = cy - r * 0.35
    d.ellipse([cx - 2 * r, top_cy - r, cx, top_cy + r], fill=fill)
    d.ellipse([cx, top_cy - r, cx + 2 * r, top_cy + r], fill=fill)
    d.polygon(
        [
            (cx - 2 * r, top_cy + r * 0.15),
            (cx + 2 * r, top_cy + r * 0.15),
            (cx, top_cy + r * 2.35),
        ],
        fill=fill,
    )


def rotated_rect_points(cx, cy, half_thick, half_len, angle_rad):
    ux, uy = math.cos(angle_rad), math.sin(angle_rad)
    tx, ty = -uy, ux
    pts = []
    for su, st in ((-1, -1), (1, -1), (1, 1), (-1, 1)):
        pts.append((cx + su * half_thick * ux + st * half_len * tx,
                    cy + su * half_thick * uy + st * half_len * ty))
    return pts


# ----------------------------------------------------------------------------
# Watch body
# ----------------------------------------------------------------------------
def draw_body(img):
    d = ImageDraw.Draw(img, "RGBA")

    # soft drop shadow under the watch
    shadow = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    sd = ImageDraw.Draw(shadow)
    sd.ellipse([CX - px(384), CY - px(374), CX + px(384), CY + px(394)], fill=(0, 0, 0, 190))
    shadow = shadow.filter(ImageFilter.GaussianBlur(px(26)))
    img.alpha_composite(shadow)

    # strap hints (top & bottom, fading out toward the canvas edge)
    strap = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    st = ImageDraw.Draw(strap)
    sw = px(114)
    st.rectangle([CX - sw, CY - px(470), CX + sw, CY - px(300)], fill=(27, 29, 35, 255))
    st.rectangle([CX - sw, CY + px(300), CX + sw, CY + px(470)], fill=(27, 29, 35, 255))
    # subtle side stitching lines
    st.line([(CX - sw + px(2), CY - px(470)), (CX - sw + px(2), CY - px(300))], fill=(46, 50, 60, 255), width=SS * 2)
    st.line([(CX + sw - px(2), CY - px(470)), (CX + sw - px(2), CY - px(300))], fill=(46, 50, 60, 255), width=SS * 2)
    st.line([(CX - sw + px(2), CY + px(300)), (CX - sw + px(2), CY + px(470))], fill=(46, 50, 60, 255), width=SS * 2)
    st.line([(CX + sw - px(2), CY + px(300)), (CX + sw - px(2), CY + px(470))], fill=(46, 50, 60, 255), width=SS * 2)
    # fade mask toward canvas edges
    smask = Image.new("L", (N, N), 0)
    smd = ImageDraw.Draw(smask)
    fade_start = px(388)
    fade_end = px(450)
    for y in range(0, N):
        dist = abs(y - CY)
        if dist <= fade_start:
            a = 255
        elif dist >= fade_end:
            a = 0
        else:
            a = int(255 * (1.0 - (dist - fade_start) / (fade_end - fade_start)))
        if a > 0:
            smd.line([(0, y), (N, y)], fill=a)
    strap.putalpha(Image.composite(strap.getchannel("A"), Image.new("L", (N, N), 0), smask))
    img.alpha_composite(strap)

    # side buttons (2 left, 3 right) — Forerunner 965 five-button layout
    for deg, side in [(-27, 1), (0, 1), (27, 1), (153, -1), (207, -1)]:
        ang = math.radians(deg)
        r = px(379)
        bx = CX + math.cos(ang) * r * (1 if side > 0 else 1)
        by = CY + math.sin(ang) * r
        pts = rotated_rect_points(bx, by, px(11), px(25), ang)
        d.polygon(pts, fill=(38, 42, 51, 255), outline=(66, 71, 83, 255))
        inner = rotated_rect_points(bx - math.cos(ang) * px(2), by - math.sin(ang) * px(2), px(5), px(19), ang)
        d.polygon(inner, fill=(30, 33, 40, 255))

    # outer case edge
    R_CASE = px(CASE_R_F)
    d.ellipse([CX - R_CASE, CY - R_CASE, CX + R_CASE, CY + R_CASE], fill=(24, 27, 34, 255))

    # brushed dark titanium bezel: concentric gradient rings
    R_BEZEL = px(BEZEL_R_F)
    ring_count = int((R_CASE - R_BEZEL) / SS)
    for i in range(ring_count):
        t = i / max(1, ring_count - 1)
        r = R_CASE - i * SS
        col = lerp((50, 55, 66), (20, 22, 28), t)
        d.ellipse([CX - r, CY - r, CX + r, CY + r], outline=col + (255,), width=SS * 2)

    # top-left specular highlight & bottom-right shade on bezel rim
    hi = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    hd = ImageDraw.Draw(hi)
    r_mid = px(369)
    hd.arc([CX - r_mid, CY - r_mid, CX + r_mid, CY + r_mid], start=188, end=262, fill=(120, 128, 144, 170), width=SS * 4)
    hd.arc([CX - r_mid, CY - r_mid, CX + r_mid, CY + r_mid], start=8, end=82, fill=(88, 94, 108, 120), width=SS * 3)
    hi = hi.filter(ImageFilter.GaussianBlur(SS * 2))
    img.alpha_composite(hi)

    # outer & inner rim lines
    d.ellipse([CX - R_CASE, CY - R_CASE, CX + R_CASE, CY + R_CASE], outline=(8, 9, 12, 255), width=SS * 3)
    d.ellipse([CX - px(374), CY - px(374), CX + px(374), CY + px(374)], outline=(58, 63, 74, 180), width=SS * 1)

    # GARMIN wordmark on bottom bezel
    g_font = font(11.5, bold=False)
    draw_text_center(d, CX, CY + px(346), "GARMIN", g_font, (122, 128, 140), tracking=px(1.6))

    # screen well (inner dark ring + anti-glare step)
    d.ellipse([CX - px(324), CY - px(324), CX + px(324), CY + px(324)], fill=(4, 5, 8, 255))
    d.ellipse([CX - R_BEZEL, CY - R_BEZEL, CX + R_BEZEL, CY + R_BEZEL], fill=(8, 9, 13, 255))


def draw_screen_bg(img):
    """Matte Ink Black AMOLED screen with a very subtle radial lift."""
    R = px(SCREEN_R_F)
    layer = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    steps = 120
    for i in range(steps):
        t = i / (steps - 1)
        r = R * (1.0 - t)
        col = lerp((8, 9, 13), (12, 13, 19), t ** 1.6)
        d.ellipse([CX - r, CY - r, CX + r, CY + r], fill=col + (255,))
    # clip to screen circle
    mask = Image.new("L", (N, N), 0)
    ImageDraw.Draw(mask).ellipse([CX - R, CY - R, CX + R, CY + R], fill=255)
    img.paste(layer, (0, 0), mask)

    # faint glass sheen (top-left) clipped to screen
    sheen = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    sd = ImageDraw.Draw(sheen)
    sd.ellipse([CX - R * 1.15, CY - R * 1.45, CX + R * 0.35, CY + R * 0.15], fill=(255, 255, 255, 9))
    sheen = sheen.filter(ImageFilter.GaussianBlur(px(30)))
    sheen_clip = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    sheen_clip.paste(sheen, (0, 0), mask)
    img.alpha_composite(sheen_clip)

    # inner edge vignette (screen recess)
    vig = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    vd = ImageDraw.Draw(vig)
    vd.ellipse([CX - R, CY - R, CX + R, CY + R], outline=(0, 0, 0, 150), width=px(10))
    vig = vig.filter(ImageFilter.GaussianBlur(px(5)))
    vig_clip = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    vig_clip.paste(vig, (0, 0), mask)
    img.alpha_composite(vig_clip)


# ----------------------------------------------------------------------------
# Watch face content (mirrors ERCWatchFaceView.mc layout)
# ----------------------------------------------------------------------------
def draw_face(img):
    d = ImageDraw.Draw(img, "RGBA")
    k = K_F * SS  # 454-space unit -> render px

    # ---------- 1) Top Center: Battery (BIGGER) ----------
    bat_cy = sy(50)
    bat_text = "71%"
    bat_font = font(32, True)
    bat_icon_w = 34 * k
    bat_icon_h = 18 * k
    bat_gap = 8 * k
    bat_tw = text_width(d, bat_text, bat_font, tracking=k * 0.4)
    bat_x0 = CX - (bat_icon_w + bat_gap + bat_tw) / 2
    draw_battery(d, bat_x0, bat_cy, bat_icon_w, bat_icon_h, 71, WARM_GREY, SAIL)
    draw_text_left(d, bat_x0 + bat_icon_w + bat_gap, bat_cy - k * 0.5, bat_text, bat_font, SAIL, tracking=k * 0.4)

    # ---------- 2) Upper Left: Date (BIGGER, on top) + Monthly km (below) ----------
    # Date on TOP line (bigger!)
    date_x = sx(66)
    date_cy = sy(108)
    date_font = font(41, True)
    d1 = "12/"
    d2 = "24"
    d3 = " THU"
    draw_text_left(d, date_x, date_cy, d1, date_font, SAIL, tracking=-k * 0.3)
    w1 = text_width(d, d1, date_font, tracking=-k * 0.3)
    draw_text_left(d, date_x + w1, date_cy, d2, date_font, DUSTY_PEACH, tracking=-k * 0.3)
    w2 = text_width(d, d2, date_font, tracking=-k * 0.3)
    draw_text_left(d, date_x + w1 + w2, date_cy, d3, date_font, SAIL, tracking=k * 0.1)

    # Monthly km BELOW date (shifted left) + Body Battery icon & 2-digit value
    km_x = sx(44)
    km_cy = sy(157)
    km_num = "65.5"
    km_unit = "km"
    km_font = font(42, True)
    unit_font = font(24, True)
    draw_text_left(d, km_x, km_cy, km_num, km_font, DUSTY_PEACH, tracking=-k * 0.5)
    km_w = text_width(d, km_num, km_font, tracking=-k * 0.5)
    draw_text_left(d, km_x + km_w + 3 * k, km_cy + 4 * k, km_unit, unit_font, WARM_GREY, tracking=0)
    unit_w = text_width(d, km_unit, unit_font, tracking=0)

    # Body Battery icon (gauge arc + person figure inside, original design) + 98
    bb_x = km_x + km_w + 3 * k + unit_w + 18 * k
    bb_r = 12.5 * k
    bx, by = bb_x + bb_r, km_cy
    # Open gauge arc (top gap removed like energy ring)
    d.arc([bb_x, km_cy - bb_r, bb_x + bb_r * 2, km_cy + bb_r],
          start=135, end=405, fill=DUSTY_PEACH, width=max(1, round(2.4 * k)))
    # Minimal head dot + V-shaped shoulders/arms inside
    hr = 3.1 * k
    d.ellipse([bx - hr, by - 6.2 * k - hr, bx + hr, by - 6.2 * k + hr], fill=DUSTY_PEACH)
    d.line([(bx - 6.0 * k, by - 1.2 * k), (bx, by + 2.8 * k), (bx + 6.0 * k, by - 1.2 * k)],
           fill=DUSTY_PEACH, width=max(1, round(2.4 * k)))
    d.line([(bx, by + 2.4 * k), (bx, by + 7.2 * k)],
           fill=DUSTY_PEACH, width=max(1, round(2.4 * k)))
    draw_text_left(d, bb_x + bb_r * 2 + 5 * k, km_cy, "98", font(36, True), SAIL, tracking=-k * 0.3)

    # ---------- 3) Upper Right: BIG Heart Rate Circle (smooth ERC ring, no ticks) ----------
    hr_cx = sx(322)
    hr_cy = sy(126)
    hr_r = 62 * k
    ring_w = max(2, round(7.5 * k))
    d.ellipse([hr_cx - hr_r, hr_cy - hr_r, hr_cx + hr_r, hr_cy + hr_r],
              outline=TRACK, width=ring_w)
    d.arc([hr_cx - hr_r, hr_cy - hr_r, hr_cx + hr_r, hr_cy + hr_r],
          start=-90, end=135, fill=DUSTY_PEACH, width=ring_w)
    draw_heart(d, hr_cx, hr_cy - 25 * k, 27 * k, DUSTY_PEACH)
    draw_text_center(d, hr_cx, hr_cy + 16 * k, "71", font(54, True), SAIL, tracking=-k * 0.6)

    # ---------- 4) CENTER: FULL-SIZE Time + Recovery icon & 46 on far right ----------
    time_text = "13:59"
    target_w = px(SCREEN_R_F) * 1.24
    size_guess = 120.0
    probe = font(size_guess, True)
    w_probe = text_width(d, time_text, probe, tracking=-size_guess * 0.03 * SS)
    scale = target_w / w_probe
    time_final_size = size_guess * scale
    time_font = font(time_final_size, True)
    tracking_time = -size_guess * 0.03 * scale * SS
    time_cy = sy(236)
    time_cx = sx(205)
    draw_text_center(d, time_cx, time_cy, time_text, time_font, SAIL, tracking=tracking_time)

    # Recovery icon (circle + plus) + 2-digit hours tucked cleanly in far-right pocket
    rec_cx = sx(404)
    rec_icon_cy = sy(215)
    rec_r = 13.5 * k
    d.ellipse([rec_cx - rec_r, rec_icon_cy - rec_r, rec_cx + rec_r, rec_icon_cy + rec_r],
              outline=DUSTY_PEACH, width=max(1, round(2.5 * k)))
    pl = 6.8 * k
    d.line([(rec_cx - pl, rec_icon_cy), (rec_cx + pl, rec_icon_cy)],
           fill=DUSTY_PEACH, width=max(1, round(2.6 * k)))
    d.line([(rec_cx, rec_icon_cy - pl), (rec_cx, rec_icon_cy + pl)],
           fill=DUSTY_PEACH, width=max(1, round(2.6 * k)))
    draw_text_center(d, rec_cx, sy(249), "46", font(31, True), SAIL, tracking=-k * 0.3)

    # ---------- 5) Lower Row: STEPS / VO2 / TEMP (tighter vertical height) ----------
    lx = sx(108)
    draw_text_center(d, lx, sy(306), "STEPS", font(27, True), WARM_GREY, tracking=k * 0.4)
    draw_text_center(d, lx, sy(335), "2480", font(48, True), SAIL, tracking=-k * 0.5)

    rx = sx(346)
    draw_text_center(d, rx, sy(306), "TEMP", font(27, True), WARM_GREY, tracking=k * 0.4)
    draw_text_center(d, rx, sy(335), "17°C", font(46, True), SAIL, tracking=-k * 0.5)

    draw_text_center(d, CX, sy(306), "VO2", font(27, True), DUSTY_PEACH, tracking=k * 0.4)
    draw_text_center(d, CX, sy(335), "47", font(48, True), SAIL, tracking=-k * 0.5)

    # Subtle vertical dividers
    for dx in (sx(180), sx(274)):
        d.line([(dx, sy(292)), (dx, sy(354))], fill=TRACK, width=max(1, round(1.5 * k)))

    # ---------- 6) Bottom: Original ERC + Crew Rank Pill (BIGGER) ----------
    pill_w = 212 * k
    pill_h = 40 * k
    pill_cy = sy(396)
    d.rounded_rectangle(
        [CX - pill_w / 2, pill_cy - pill_h / 2, CX + pill_w / 2, pill_cy + pill_h / 2],
        radius=pill_h / 2,
        fill=DUSTY_PEACH,
    )
    draw_text_center(d, CX, pill_cy - k * 0.4, "ERC  ·  #12 / 28", font(23.5, True), INK_BLACK, tracking=k * 0.5)


def main():
    # Deep dark studio backdrop with soft radial lift
    bg = Image.new("RGBA", (N, N), (5, 6, 9, 255))
    bd = ImageDraw.Draw(bg)
    steps = 140
    for i in range(steps):
        t = i / (steps - 1)
        r = (N * 0.78) * (1 - t)
        col = lerp((5, 6, 9), (22, 24, 31), t ** 2.0)
        bd.ellipse([CX - r, CY - r, CX + r, CY + r], fill=col + (255,))
    # subtle vignette corners
    bg = bg.filter(ImageFilter.GaussianBlur(px(1)))

    img = bg.copy()
    draw_body(img)
    draw_screen_bg(img)
    draw_face(img)

    out = img.resize((FINAL, FINAL), Image.LANCZOS).convert("RGB")
    out.save("erc-watchface-preview.png", "PNG", optimize=True)
    print("saved erc-watchface-preview.png (v11)", out.size)


if __name__ == "__main__":
    main()
