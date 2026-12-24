using Toybox.ActivityMonitor;
using Toybox.Application as App;
using Toybox.Graphics;
using Toybox.Lang;
using Toybox.Math as Math;
using Toybox.SensorHistory;
using Toybox.System;
using Toybox.Time;
using Toybox.Time.Gregorian;
using Toybox.UserProfile;
using Toybox.WatchUi as Ui;
using Toybox.Weather;

// ERC (EcoDelta Running Crew) — "v11" clean, matte, numeric watch face.
//
// Layout (reference 454 x 454 canvas; every coordinate scales with screen width `u = W / 454`):
//
//                    (bat) 71%                       <- top center (y=50)
//            12/24 THU            ( HR ring )        <- upper left BIG date (x=66, y=108)
//            65.5 km (BB) 98      (   ♥ 71   )        <- monthly km + Body Battery (x=44, y=157)
//                   13:59                ⊕ 46        <- hero time (time_cx=205, cy=236) + recovery pocket
//         STEPS    |    VO2    |    TEMP             <- lower row (labels y=306, values y=335)
//          2480    |     47    |    17°C
//            ( ERC · #12 / 28 )                     <- bottom pill (y=396, w=212, h=40)
//
// 100% original ERC design: no outer bezel arcs, no tick marks, no center step bar graph.
// User customization comes from Connect IQ settings (properties.xml / settings.xml):
//   accentTheme         0 ERC Peach | 1 Sail | 2 Mint | 3 Neon Yellow
//   bottomLeft/Center/RightField  0 Steps | 1 VO2 | 2 Temp | 3 Body Battery | 4 Calories | 5 Weekly km
//   badgeMode           0 ERC · crew rank | 1 ERC only | 2 monthly km / goal
//   use24Hour           true = 24h, false = 12h (+ AM/PM under the recovery pocket)
//   monthlyGoalKm       monthly distance target
//
// Low-power / AOD: dimmed palette, date + km + time redrawn with a 2 px pixel-shift cycle
// every minute to protect the AMOLED panel from burn-in; onPartialUpdate only clips the time box.
class ERCWatchFaceView extends Ui.WatchFace {
    private const COLOR_BG = 0x0A0B10;        // Ink Black
    private const COLOR_PEACH = 0xF2B8A7;     // Dusty Peach
    private const COLOR_SAIL = 0xF5F1EA;      // Sail
    private const COLOR_GREY = 0x999FA6;      // Warm Grey
    private const COLOR_TRACK = 0x23252D;     // subtle divider / HR track ring

    private const COLOR_ACCENT_MINT = 0x7EE0C3;
    private const COLOR_ACCENT_NEON = 0xE9F571;

    private const COLOR_AOD_TIME = 0x6E6B66;
    private const COLOR_AOD_GREY = 0x4A4D53;

    private const COLOR_AOD_PEACH = 0x7C5B52;
    private const COLOR_AOD_SAIL = 0x7D7A74;
    private const COLOR_AOD_MINT = 0x3E6E60;
    private const COLOR_AOD_NEON = 0x747A39;

    private const BASE_SIZE = 454.0;

    // Lower-row field ids (must match the list values in settings.xml)
    private const FIELD_STEPS = 0;
    private const FIELD_VO2 = 1;
    private const FIELD_TEMP = 2;
    private const FIELD_BODY = 3;
    private const FIELD_CAL = 4;
    private const FIELD_WEEK = 5;
    private const FIELD_MAX = 5;

    private var mLowPower as Lang.Boolean = false;

    function initialize() {
        WatchFace.initialize();
    }

    function onLayout(dc as Graphics.Dc) as Void {
    }

    function onShow() as Void {
        Ui.requestUpdate();
    }

    function onHide() as Void {
    }

    function onEnterSleep() as Void {
        mLowPower = true;
    }

    function onExitSleep() as Void {
        mLowPower = false;
    }

    // Optional partial update: called once per second during low-power display for the
    // first 59 seconds of every minute. Only the dim time box is clipped and redrawn.
    function onPartialUpdate(dc as Graphics.Dc) as Void {
        if (!mLowPower) {
            return;
        }
        var W = dc.getWidth();
        var u = W / BASE_SIZE;

        var clock = System.getClockTime();
        var use24 = is24Hour();
        var tArr = formatTime(clock, use24);
        var timeStr = tArr[0] as Lang.String;

        var timeFont = Graphics.FONT_NUMBER_MEDIUM;
        var timeH = dc.getFontHeight(timeFont);
        var timeW = dc.getTextWidthInPixels(timeStr, timeFont);

        var shift = Math.round(2.0 * u).toNumber();
        if (shift < 1) {
            shift = 1;
        }
        var phase = clock.min % 4;
        var ox = ((phase == 1) || (phase == 2)) ? shift : 0;
        var oy = ((phase == 2) || (phase == 3)) ? shift : 0;

        var timeCx = Math.round(205 * u).toNumber();
        var timeCy = Math.round(236 * u).toNumber();

        var clipX = timeCx - timeW / 2 - (2 * shift) - 4;
        if (clipX < 0) {
            clipX = 0;
        }
        var clipW = timeW + (4 * shift) + 8;
        if (clipX + clipW > W) {
            clipW = W - clipX;
        }
        var top = timeCy - timeH / 2 + oy;
        var clipY = top - 2;
        var clipH = timeH + 4;

        dc.setClip(clipX, clipY, clipW, clipH);
        dc.setColor(COLOR_BG, COLOR_BG);
        dc.fillRectangle(clipX, clipY, clipW, clipH);
        dc.setColor(COLOR_AOD_TIME, COLOR_BG);
        dc.drawText(timeCx + ox, top, timeFont, timeStr, Graphics.TEXT_JUSTIFY_CENTER);
        dc.clearClip();
    }

    function onUpdate(dc as Graphics.Dc) as Void {
        dc.setColor(COLOR_BG, COLOR_BG);
        dc.clear();
        if (mLowPower) {
            drawAod(dc);
            return;
        }
        drawFull(dc);
    }

    // ---------------------------------------------------------------------
    // Full (high power) layout — v11
    // ---------------------------------------------------------------------
    private function drawFull(dc as Graphics.Dc) as Void {
        var W = dc.getWidth();
        var u = W / BASE_SIZE;
        var cx = W / 2;

        var clock = System.getClockTime();
        var g = Gregorian.info(Time.now(), Time.FORMAT_SHORT);

        var accent = getAccent();
        var bg = COLOR_BG;
        var xtFont = Graphics.FONT_XTINY;
        var tinyFont = Graphics.FONT_TINY;
        var xtH = dc.getFontHeight(xtFont);

        var summary = getSummary();
        var bb = getBodyBattery();

        // Geometry anchors (454-space, scaled by u)
        var hrCx = Math.round(322 * u).toNumber();
        var hrCy = Math.round(126 * u).toNumber();
        var hrR = Math.round(62 * u).toNumber();
        var recCx = Math.round(404 * u).toNumber();
        var recR = Math.round(13.5 * u).toNumber();
        var recIconCy = Math.round(215 * u).toNumber();
        var recValCy = Math.round(249 * u).toNumber();

        // ---------- 1) Top center: battery icon + % (y=50) ----------
        var batteryPct = getBatteryPercent();
        var batteryStr = (batteryPct >= 0) ? batteryPct.format("%d") + "%" : "--%";
        var batFont = xtFont;
        var batTextW = dc.getTextWidthInPixels(batteryStr, batFont);
        var batIconW = Math.round(34 * u).toNumber();
        var batIconH = Math.round(18 * u).toNumber();
        var batGap = Math.round(8 * u).toNumber();
        var batCy = Math.round(50 * u).toNumber();
        var batTotal = batIconW + batGap + batTextW;
        var batX = cx - batTotal / 2;
        drawBatteryIcon(dc, batX, batCy - batIconH / 2, batIconW, batIconH, batteryPct, u);
        dc.setColor(COLOR_SAIL, bg);
        dc.drawText(batX + batIconW + batGap, batCy - xtH / 2, batFont, batteryStr, Graphics.TEXT_JUSTIFY_LEFT);

        // ---------- 2) Upper left top line: BIG date 12/24 THU (x=66, y=108) ----------
        var monthNum = g.month as Lang.Number;
        var dayNum = g.day as Lang.Number;
        var dowNum = g.day_of_week as Lang.Number;
        var dowIndex = dowNum - 1;
        if (dowIndex < 0 || dowIndex > 6) {
            dowIndex = 0;
        }
        var dayNames = ["SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT"];
        var dowStr = dayNames[dowIndex] as Lang.String;
        var dateMonth = monthNum.format("%02d") + "/";
        var dateDay = dayNum.format("%02d");
        var dateDow = " " + dowStr;
        var dateStr = dateMonth + dateDay + dateDow;

        var dateBaseX = Math.round(66 * u).toNumber();
        var dateMaxRight = hrCx - hrR - Math.round(6 * u).toNumber();
        var dateFont = xtFont;
        if (dc.getTextWidthInPixels(dateStr, tinyFont) <= (dateMaxRight - dateBaseX)) {
            dateFont = tinyFont;
        }
        var dateW = dc.getTextWidthInPixels(dateStr, dateFont);
        var dateX = dateBaseX;
        if (dateX + dateW > dateMaxRight) {
            dateX = dateMaxRight - dateW;
            if (dateX < Math.round(14 * u).toNumber()) {
                dateX = Math.round(14 * u).toNumber();
            }
        }
        var dateCy = Math.round(108 * u).toNumber();
        var dateH = dc.getFontHeight(dateFont);
        var dateY = dateCy - dateH / 2;
        var monthW = dc.getTextWidthInPixels(dateMonth, dateFont);
        var dayW = dc.getTextWidthInPixels(dateDay, dateFont);

        dc.setColor(COLOR_SAIL, bg);
        dc.drawText(dateX, dateY, dateFont, dateMonth, Graphics.TEXT_JUSTIFY_LEFT);
        dc.setColor(accent, bg);
        dc.drawText(dateX + monthW, dateY, dateFont, dateDay, Graphics.TEXT_JUSTIFY_LEFT);
        dc.setColor(COLOR_SAIL, bg);
        dc.drawText(dateX + monthW + dayW, dateY, dateFont, dateDow, Graphics.TEXT_JUSTIFY_LEFT);

        // ---------- 3) Upper left bottom line: monthly km + Body Battery (x=44, y=157) ----------
        var kmStr = "--";
        if (summary != null) {
            var kmVal = summary.get("monthly_km");
            if (kmVal != null) {
                kmStr = kmToString(kmVal);
            }
        }
        var bbStr = (bb != null) ? (bb as Lang.Number).format("%02d") : "--";

        var kmX = Math.round(44 * u).toNumber();
        var kmCy = Math.round(157 * u).toNumber();
        // Ring left boundary at the km row height: cx - sqrt(r^2 - (dy)^2) ≈ hrCx - 53.7*u
        var kmMaxRight = hrCx - Math.round(54 * u).toNumber();

        var kmUnitStr = "km";
        var unitFont = xtFont;
        var bbFont = xtFont;
        var kmNumFont = tinyFont;
        var gapKmUnit = Math.round(3 * u).toNumber();
        var gapUnitIcon = Math.round(14 * u).toNumber();
        var iconD = Math.round(25 * u).toNumber();
        var gapIconVal = Math.round(5 * u).toNumber();

        var wUnit = dc.getTextWidthInPixels(kmUnitStr, unitFont);
        var wBb = dc.getTextWidthInPixels(bbStr, bbFont);
        var wKmNum = dc.getTextWidthInPixels(kmStr, kmNumFont);
        var kmTotalW = wKmNum + gapKmUnit + wUnit + gapUnitIcon + iconD + gapIconVal + wBb;

        if (kmX + kmTotalW > kmMaxRight) {
            kmNumFont = xtFont;
            wKmNum = dc.getTextWidthInPixels(kmStr, kmNumFont);
            kmTotalW = wKmNum + gapKmUnit + wUnit + gapUnitIcon + iconD + gapIconVal + wBb;
        }
        if (kmX + kmTotalW > kmMaxRight) {
            gapKmUnit = Math.round(2 * u).toNumber();
            gapUnitIcon = Math.round(7 * u).toNumber();
            gapIconVal = Math.round(3 * u).toNumber();
            iconD = Math.round(21 * u).toNumber();
            kmTotalW = wKmNum + gapKmUnit + wUnit + gapUnitIcon + iconD + gapIconVal + wBb;
        }

        var kmNumH = dc.getFontHeight(kmNumFont);
        dc.setColor(accent, bg);
        dc.drawText(kmX, kmCy - kmNumH / 2, kmNumFont, kmStr, Graphics.TEXT_JUSTIFY_LEFT);
        var curX = kmX + wKmNum + gapKmUnit;
        dc.setColor(COLOR_GREY, bg);
        dc.drawText(curX, kmCy + Math.round(3 * u).toNumber() - xtH / 2, unitFont, kmUnitStr, Graphics.TEXT_JUSTIFY_LEFT);
        curX += wUnit + gapUnitIcon;
        drawBodyBatteryIcon(dc, curX + iconD / 2, kmCy, iconD, accent, u);
        curX += iconD + gapIconVal;
        dc.setColor(COLOR_SAIL, bg);
        dc.drawText(curX, kmCy - xtH / 2, bbFont, bbStr, Graphics.TEXT_JUSTIFY_LEFT);

        // ---------- 4) Upper right: smooth HR ring + heart + BIG HR number ----------
        var hr = getHeartRate();
        var hrStr = (hr != null) ? (hr as Lang.Number).format("%d") : "--";
        var ringW = Math.max(2, Math.round(7.5 * u).toNumber());
        dc.setPenWidth(ringW);
        dc.setColor(COLOR_TRACK, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(hrCx, hrCy, hrR);
        if (hr != null) {
            // Gauge: share of a 190 bpm max, clamped to 4%..100% of the circle.
            var frac = (hr as Lang.Number).toFloat() / 190.0;
            if (frac < 0.04) {
                frac = 0.04;
            }
            if (frac > 1.0) {
                frac = 1.0;
            }
            dc.setColor(accent, Graphics.COLOR_TRANSPARENT);
            drawClockwiseArc(dc, hrCx, hrCy, hrR, 90.0, 360.0 * frac);
        }
        dc.setPenWidth(1);

        drawHeart(dc, hrCx, hrCy - Math.round(24 * u).toNumber(), Math.round(27 * u).toNumber(), accent);

        var hrNumFont = Graphics.FONT_MEDIUM;
        var hrMaxW = Math.round(92 * u).toNumber();
        if (dc.getTextWidthInPixels(hrStr, hrNumFont) > hrMaxW) {
            hrNumFont = Graphics.FONT_SMALL;
        }
        if (dc.getTextWidthInPixels(hrStr, hrNumFont) > hrMaxW) {
            hrNumFont = Graphics.FONT_TINY;
        }
        if (dc.getTextWidthInPixels(hrStr, hrNumFont) > hrMaxW) {
            hrNumFont = xtFont;
        }
        var hrNumH = dc.getFontHeight(hrNumFont);
        dc.setColor(COLOR_SAIL, bg);
        dc.drawText(hrCx, hrCy + Math.round(16 * u).toNumber() - hrNumH / 2, hrNumFont, hrStr, Graphics.TEXT_JUSTIFY_CENTER);

        // ---------- 5) Center: full-size time (time_cx=205, cy=236) ----------
        var use24 = is24Hour();
        var tArr = formatTime(clock, use24);
        var timeStr = tArr[0] as Lang.String;
        var ampm = tArr[1] as Lang.String;

        var timeCx = Math.round(205 * u).toNumber();
        var timeCy = Math.round(236 * u).toNumber();
        var recRightLimit = recCx - recR - Math.round(8 * u).toNumber();
        var maxTimeW = 2 * (recRightLimit - timeCx);

        var timeFont = Graphics.FONT_NUMBER_MEDIUM;
        var timeW = dc.getTextWidthInPixels(timeStr, timeFont);
        if (timeW > maxTimeW) {
            timeFont = Graphics.FONT_NUMBER_MILD;
            timeW = dc.getTextWidthInPixels(timeStr, timeFont);
        }
        if (timeW > maxTimeW) {
            timeFont = Graphics.FONT_LARGE;
            timeW = dc.getTextWidthInPixels(timeStr, timeFont);
        }
        var timeH = dc.getFontHeight(timeFont);
        dc.setColor(COLOR_SAIL, bg);
        dc.drawText(timeCx, timeCy - timeH / 2, timeFont, timeStr, Graphics.TEXT_JUSTIFY_CENTER);

        // ---------- 6) Far-right pocket: recovery icon (y=215) + 2-digit hours (y=249) ----------
        var rec = getRecoveryHours();
        var recStr = (rec != null) ? (rec as Lang.Number).format("%02d") : "--";
        drawRecoveryIcon(dc, recCx, recIconCy, recR, accent, u);
        dc.setColor(COLOR_SAIL, bg);
        dc.drawText(recCx, recValCy - xtH / 2, xtFont, recStr, Graphics.TEXT_JUSTIFY_CENTER);

        if (ampm.length() > 0) {
            dc.setColor(COLOR_GREY, bg);
            dc.drawText(recCx, Math.round(276 * u).toNumber() - xtH / 2, xtFont, ampm, Graphics.TEXT_JUSTIFY_CENTER);
        }

        // ---------- 7) Lower row: 3 customizable columns (labels y=306, values y=335) ----------
        var leftId = getFieldId("bottomLeftField", FIELD_STEPS);
        var centerId = getFieldId("bottomCenterField", FIELD_VO2);
        var rightId = getFieldId("bottomRightField", FIELD_TEMP);
        var ids = [leftId, centerId, rightId];
        var centers = [Math.round(108 * u).toNumber(), cx, Math.round(346 * u).toNumber()];

        var dividerTop = Math.round(292 * u).toNumber();
        var dividerBottom = Math.round(354 * u).toNumber();
        var divX1 = Math.round(180 * u).toNumber();
        var divX2 = Math.round(274 * u).toNumber();
        var divPen = Math.max(1, Math.round(1.5 * u).toNumber());
        dc.setColor(COLOR_TRACK, bg);
        dc.setPenWidth(divPen);
        dc.drawLine(divX1, dividerTop, divX1, dividerBottom);
        dc.drawLine(divX2, dividerTop, divX2, dividerBottom);
        dc.setPenWidth(1);

        var labelCy = Math.round(306 * u).toNumber();
        var valueCy = Math.round(335 * u).toNumber();
        var maxColW = Math.round(132 * u).toNumber();

        for (var i = 0; i < 3; i++) {
            var id = ids[i] as Lang.Number;
            var colX = centers[i] as Lang.Number;
            var label = getFieldLabel(id);
            var value = getFieldValue(id, bb);

            dc.setColor((id == FIELD_VO2) ? accent : COLOR_GREY, bg);
            dc.drawText(colX, labelCy - xtH / 2, xtFont, label, Graphics.TEXT_JUSTIFY_CENTER);

            var valueFont = Graphics.FONT_TINY;
            if (dc.getTextWidthInPixels(value, valueFont) > maxColW) {
                valueFont = xtFont;
            }
            var valueH = dc.getFontHeight(valueFont);
            dc.setColor(COLOR_SAIL, bg);
            dc.drawText(colX, valueCy - valueH / 2, valueFont, value, Graphics.TEXT_JUSTIFY_CENTER);
        }

        // ---------- 8) Bottom pill (y=396, w=212, h=40, accent fill, Ink Black text) ----------
        var pillW = Math.round(212 * u).toNumber();
        var pillH = Math.round(40 * u).toNumber();
        var pillCy = Math.round(396 * u).toNumber();
        var pillX = cx - pillW / 2;
        var pillY = pillCy - pillH / 2;

        dc.setColor(accent, accent);
        dc.fillRoundedRectangle(pillX, pillY, pillW, pillH, pillH / 2);

        var badgeMode = getBadgeMode();
        var goalKm = getGoalKm();
        var badgeFont = xtFont;
        var pillMaxW = pillW - Math.round(20 * u).toNumber();
        var badgeText = buildBadgeText(badgeMode, summary, goalKm, false);
        if (dc.getTextWidthInPixels(badgeText, badgeFont) > pillMaxW) {
            badgeText = buildBadgeText(badgeMode, summary, goalKm, true);
        }
        var badgeH = dc.getFontHeight(badgeFont);
        dc.setColor(COLOR_BG, accent);
        dc.drawText(cx, pillCy - badgeH / 2, badgeFont, badgeText, Graphics.TEXT_JUSTIFY_CENTER);
    }

    // ---------------------------------------------------------------------
    // Low-power / Always-On display: dim palette + 2 px pixel shift cycle
    // ---------------------------------------------------------------------
    private function drawAod(dc as Graphics.Dc) as Void {
        var W = dc.getWidth();
        var u = W / BASE_SIZE;
        var clock = System.getClockTime();
        var accentAod = getAccentAod();

        var shift = Math.round(2.0 * u).toNumber();
        if (shift < 1) {
            shift = 1;
        }
        var phase = clock.min % 4;
        var ox = ((phase == 1) || (phase == 2)) ? shift : 0;
        var oy = ((phase == 2) || (phase == 3)) ? shift : 0;

        var xtFont = Graphics.FONT_XTINY;
        var xtH = dc.getFontHeight(xtFont);

        var g = Gregorian.info(Time.now(), Time.FORMAT_SHORT);
        var monthNum = g.month as Lang.Number;
        var dayNum = g.day as Lang.Number;
        var dowNum = g.day_of_week as Lang.Number;
        var dowIndex = dowNum - 1;
        if (dowIndex < 0 || dowIndex > 6) {
            dowIndex = 0;
        }
        var dayNames = ["SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT"];
        var dowStr = dayNames[dowIndex] as Lang.String;
        var dateStr = monthNum.format("%02d") + "/" + dayNum.format("%02d") + " " + dowStr;

        dc.setColor(COLOR_AOD_GREY, COLOR_BG);
        dc.drawText(Math.round(66 * u).toNumber() + ox, Math.round(108 * u).toNumber() - xtH / 2 + oy, xtFont, dateStr, Graphics.TEXT_JUSTIFY_LEFT);

        var summary = getSummary();
        var kmStr = "--";
        if (summary != null) {
            var kmVal = summary.get("monthly_km");
            if (kmVal != null) {
                kmStr = kmToString(kmVal);
            }
        }
        dc.setColor(accentAod, COLOR_BG);
        dc.drawText(Math.round(44 * u).toNumber() + ox, Math.round(157 * u).toNumber() - xtH / 2 + oy, xtFont, kmStr + " km", Graphics.TEXT_JUSTIFY_LEFT);

        var use24 = is24Hour();
        var tArr = formatTime(clock, use24);
        var timeStr = tArr[0] as Lang.String;
        var timeFont = Graphics.FONT_NUMBER_MEDIUM;
        var timeH = dc.getFontHeight(timeFont);
        var timeCx = Math.round(205 * u).toNumber();
        var timeCy = Math.round(236 * u).toNumber();
        dc.setColor(COLOR_AOD_TIME, COLOR_BG);
        dc.drawText(timeCx + ox, timeCy - timeH / 2 + oy, timeFont, timeStr, Graphics.TEXT_JUSTIFY_CENTER);
    }

    // ---------------------------------------------------------------------
    // Settings helpers (all properties are optional with safe defaults)
    // ---------------------------------------------------------------------
    private function getPropNumber(key as Lang.String, def as Lang.Number) as Lang.Number {
        var v = App.Properties.getValue(key);
        if (v instanceof Lang.Number) {
            return v as Lang.Number;
        }
        if (v instanceof Lang.Float) {
            return Math.round(v as Lang.Float).toNumber();
        }
        if (v instanceof Lang.String) {
            var n = (v as Lang.String).toNumber();
            if (n != null) {
                return n;
            }
        }
        return def;
    }

    private function getPropBool(key as Lang.String, def as Lang.Boolean) as Lang.Boolean {
        var v = App.Properties.getValue(key);
        if (v instanceof Lang.Boolean) {
            return v as Lang.Boolean;
        }
        return def;
    }

    private function getTheme() as Lang.Number {
        var t = getPropNumber("accentTheme", 0);
        if (t < 0 || t > 3) {
            return 0;
        }
        return t;
    }

    private function getAccent() as Lang.Number {
        var t = getTheme();
        if (t == 1) {
            return COLOR_SAIL;
        }
        if (t == 2) {
            return COLOR_ACCENT_MINT;
        }
        if (t == 3) {
            return COLOR_ACCENT_NEON;
        }
        return COLOR_PEACH;
    }

    private function getAccentAod() as Lang.Number {
        var t = getTheme();
        if (t == 1) {
            return COLOR_AOD_SAIL;
        }
        if (t == 2) {
            return COLOR_AOD_MINT;
        }
        if (t == 3) {
            return COLOR_AOD_NEON;
        }
        return COLOR_AOD_PEACH;
    }

    private function getFieldId(key as Lang.String, def as Lang.Number) as Lang.Number {
        var n = getPropNumber(key, def);
        if (n < 0 || n > FIELD_MAX) {
            return def;
        }
        return n;
    }

    private function getBadgeMode() as Lang.Number {
        var m = getPropNumber("badgeMode", 0);
        if (m < 0 || m > 2) {
            return 0;
        }
        return m;
    }

    private function is24Hour() as Lang.Boolean {
        return getPropBool("use24Hour", true);
    }

    private function formatTime(clock as System.ClockTime, use24 as Lang.Boolean) as Lang.Array {
        var hour = clock.hour as Lang.Number;
        var min = clock.min as Lang.Number;
        if (use24) {
            return [hour.format("%02d") + ":" + min.format("%02d"), ""];
        }
        var h12 = hour % 12;
        if (h12 == 0) {
            h12 = 12;
        }
        var ampm = (hour < 12) ? "AM" : "PM";
        return [h12.format("%d") + ":" + min.format("%02d"), ampm];
    }

    // ---------------------------------------------------------------------
    // Lower-row field labels / values
    // ---------------------------------------------------------------------
    private function getFieldLabel(id as Lang.Number) as Lang.String {
        if (id == FIELD_VO2) {
            return "VO2";
        }
        if (id == FIELD_TEMP) {
            return "TEMP";
        }
        if (id == FIELD_BODY) {
            return "BODY";
        }
        if (id == FIELD_CAL) {
            return "CAL";
        }
        if (id == FIELD_WEEK) {
            return "WEEK";
        }
        return "STEPS";
    }

    private function getFieldValue(id as Lang.Number, bb as Lang.Number?) as Lang.String {
        if (id == FIELD_VO2) {
            var vo2 = getVo2Max();
            if (vo2 != null) {
                return (vo2 as Lang.Number).format("%d");
            }
            return "--";
        }
        if (id == FIELD_TEMP) {
            var tempC = getTemperature();
            if (tempC != null) {
                return (tempC as Lang.Number).format("%d") + "°C";
            }
            return "--°C";
        }
        if (id == FIELD_BODY) {
            if (bb != null) {
                return (bb as Lang.Number).format("%02d");
            }
            return "--";
        }
        if (id == FIELD_CAL) {
            var cal = getCalories();
            if (cal != null) {
                return (cal as Lang.Number).format("%d");
            }
            return "--";
        }
        if (id == FIELD_WEEK) {
            var wk = getWeeklyDistanceKm();
            if (wk != null) {
                return (wk as Lang.Float).format("%.1f");
            }
            return "--";
        }
        var steps = getSteps();
        if (steps != null) {
            return (steps as Lang.Number).format("%d");
        }
        return "--";
    }

    private function buildBadgeText(mode as Lang.Number, summary as Lang.Dictionary?, goalKm as Lang.Number, compact as Lang.Boolean) as Lang.String {
        if (mode == 1) {
            return "ERC";
        }
        if (mode == 2) {
            var kmStr = "--";
            if (summary != null) {
                var kmVal = summary.get("monthly_km");
                if (kmVal != null) {
                    kmStr = kmToString(kmVal);
                }
            }
            if (compact) {
                return kmStr + "/" + goalKm.format("%d") + "km";
            }
            return kmStr + " / " + goalKm.format("%d") + " km";
        }
        // mode 0: ERC · crew rank
        var rankStr = "#--";
        var totalStr = "--";
        if (summary != null) {
            var rankVal = summary.get("rank");
            if (rankVal != null) {
                rankStr = "#" + intToString(rankVal, "--");
            }
            var totalVal = summary.get("total_members");
            if (totalVal != null) {
                totalStr = intToString(totalVal, "--");
            }
        }
        if (compact) {
            return "ERC·" + rankStr + "/" + totalStr;
        }
        return "ERC · " + rankStr + " / " + totalStr;
    }

    // ---------------------------------------------------------------------
    // Data helpers (all null-safe; device metrics degrade to "--")
    // ---------------------------------------------------------------------
    private function getSummary() as Lang.Dictionary? {
        var app = App.getApp();
        if (app instanceof ERCWatchFaceApp) {
            return (app as ERCWatchFaceApp).getSummary();
        }
        return null;
    }

    private function getGoalKm() as Lang.Number {
        var v = App.Properties.getValue("monthlyGoalKm");
        if (v instanceof Lang.Number) {
            var n = v as Lang.Number;
            if (n > 0) {
                return n;
            }
        }
        if (v instanceof Lang.Float) {
            var f = Math.round(v as Lang.Float).toNumber();
            if (f > 0) {
                return f;
            }
        }
        return 100;
    }

    private function getBatteryPercent() as Lang.Number {
        var stats = System.getSystemStats();
        if (stats != null) {
            var bat = stats.battery;
            if (bat != null) {
                var b = Math.round(bat).toNumber();
                if (b < 0) {
                    b = 0;
                }
                if (b > 100) {
                    b = 100;
                }
                return b;
            }
        }
        return -1;
    }

    private function getSteps() as Lang.Number? {
        var info = ActivityMonitor.getInfo();
        if (info != null && (info has :steps)) {
            var st = info.steps;
            if (st != null) {
                return Math.round(st).toNumber();
            }
        }
        return null;
    }

    private function getCalories() as Lang.Number? {
        var info = ActivityMonitor.getInfo();
        if (info != null && (info has :calories)) {
            var c = info.calories;
            if (c != null) {
                return Math.round(c).toNumber();
            }
        }
        return null;
    }

    // "Time to recovery" from the last activity, in hours (ActivityMonitor API 3.3.0).
    private function getRecoveryHours() as Lang.Number? {
        var info = ActivityMonitor.getInfo();
        if (info != null && (info has :timeToRecovery)) {
            var t = info.timeToRecovery;
            if (t != null) {
                var v = Math.round(t).toNumber();
                if (v < 0) {
                    v = 0;
                }
                if (v > 99) {
                    v = 99;
                }
                return v;
            }
        }
        return null;
    }

    // Latest Body Battery sample (0-100) from SensorHistory (API 3.3.0).
    private function getBodyBattery() as Lang.Number? {
        if ((Toybox has :SensorHistory) && (Toybox.SensorHistory has :getBodyBatteryHistory)) {
            var iter = SensorHistory.getBodyBatteryHistory({ :period => 1, :order => SensorHistory.ORDER_NEWEST_FIRST });
            if (iter != null) {
                var sample = iter.next();
                if (sample != null) {
                    var v = sample.data;
                    if (v != null) {
                        var b = Math.round(v).toNumber();
                        if (b < 0) {
                            b = 0;
                        }
                        if (b > 100) {
                            b = 100;
                        }
                        return b;
                    }
                }
            }
        }
        return null;
    }

    // Sum of daily distances in the last 7 recorded days (cm -> km).
    private function getWeeklyDistanceKm() as Lang.Float? {
        if (!(ActivityMonitor has :getHistory)) {
            return null;
        }
        var hist = ActivityMonitor.getHistory();
        if (hist == null) {
            return null;
        }
        var totalCm = 0.0;
        var count = 0;
        for (var i = 0; i < hist.size(); i++) {
            var h = hist[i];
            if (h != null && (h has :distance)) {
                var d = h.distance;
                if (d != null) {
                    totalCm += d.toFloat();
                    count++;
                }
            }
        }
        if (count == 0) {
            return null;
        }
        return totalCm / 100000.0;
    }

    private function getHeartRate() as Lang.Number? {
        // Live / most recent HR from Garmin's activity monitor cache.
        if (ActivityMonitor has :getHeartRateHistory) {
            var iter = ActivityMonitor.getHeartRateHistory(null, true);
            if (iter != null) {
                var sample = iter.next();
                if (sample != null) {
                    var hrVal = sample.heartRate;
                    if (hrVal != ActivityMonitor.INVALID_HR_SAMPLE && hrVal > 0) {
                        return hrVal;
                    }
                }
            }
        }
        // Fallback: sensor history (last sample up to the last power cycle).
        if ((Toybox has :SensorHistory) && (Toybox.SensorHistory has :getHeartRateHistory)) {
            var sIter = SensorHistory.getHeartRateHistory({ :period => 1, :order => SensorHistory.ORDER_NEWEST_FIRST });
            if (sIter != null) {
                var sSample = sIter.next();
                if (sSample != null) {
                    var sd = sSample.data;
                    if (sd != null && sd > 0) {
                        return sd;
                    }
                }
            }
        }
        return null;
    }

    private function getTemperature() as Lang.Number? {
        // Garmin cached weather (updated by the paired phone) is the primary source.
        if ((Toybox has :Weather) && (Toybox.Weather has :getCurrentConditions)) {
            var cc = Weather.getCurrentConditions();
            if (cc != null && (cc has :temperature)) {
                var t = cc.temperature;
                if (t != null) {
                    return Math.round(t).toNumber();
                }
            }
        }
        // Fallback: the watch's own temperature sensor history (°C).
        if ((Toybox has :SensorHistory) && (Toybox.SensorHistory has :getTemperatureHistory)) {
            var tIter = SensorHistory.getTemperatureHistory({ :period => 1, :order => SensorHistory.ORDER_NEWEST_FIRST });
            if (tIter != null) {
                var tSample = tIter.next();
                if (tSample != null) {
                    var tv = tSample.data;
                    if (tv != null) {
                        return Math.round(tv).toNumber();
                    }
                }
            }
        }
        return null;
    }

    private function getVo2Max() as Lang.Number? {
        if (Toybox has :UserProfile) {
            var profile = UserProfile.getProfile();
            if (profile != null && (profile has :vo2maxRunning)) {
                var v = profile.vo2maxRunning;
                if (v != null) {
                    return Math.round(v).toNumber();
                }
            }
        }
        return null;
    }

    private function kmToString(v) as Lang.String {
        if (v instanceof Lang.Float) {
            return (v as Lang.Float).format("%.1f");
        }
        if (v instanceof Lang.Number) {
            return (v as Lang.Number).toFloat().format("%.1f");
        }
        if (v instanceof Lang.String) {
            return v as Lang.String;
        }
        return "--";
    }

    private function intToString(v, fallback as Lang.String) as Lang.String {
        if (v instanceof Lang.Number) {
            return (v as Lang.Number).format("%d");
        }
        if (v instanceof Lang.Float) {
            return (v as Lang.Float).toNumber().format("%d");
        }
        return fallback;
    }

    // ---------------------------------------------------------------------
    // Tiny vector icons (no bitmap assets needed)
    // ---------------------------------------------------------------------
    private function drawClockwiseArc(dc as Graphics.Dc, cx as Lang.Number, cy as Lang.Number, r as Lang.Number, startDeg as Lang.Float, sweepDeg as Lang.Float) as Void {
        // Graphics.drawArc: 0° = 3 o'clock, 90° = 12 o'clock, 180° = 9 o'clock, 270° = 6 o'clock.
        // ARC_CLOCKWISE travels from higher to lower degrees. Split at 0° when the arc wraps.
        if (sweepDeg <= 0.0) {
            return;
        }
        if (sweepDeg >= 360.0) {
            dc.drawCircle(cx, cy, r);
            return;
        }
        var endDeg = startDeg - sweepDeg;
        if (endDeg >= 0.0) {
            dc.drawArc(cx, cy, r, Graphics.ARC_CLOCKWISE, startDeg.toNumber(), endDeg.toNumber());
        } else if (startDeg > 0.0) {
            dc.drawArc(cx, cy, r, Graphics.ARC_CLOCKWISE, startDeg.toNumber(), 0);
            dc.drawArc(cx, cy, r, Graphics.ARC_CLOCKWISE, 360, 360 + endDeg.toNumber());
        } else {
            dc.drawArc(cx, cy, r, Graphics.ARC_CLOCKWISE, (startDeg + 360.0).toNumber(), (endDeg + 360.0).toNumber());
        }
    }

    private function drawBatteryIcon(dc as Graphics.Dc, x as Lang.Number, y as Lang.Number, w as Lang.Number, h as Lang.Number, pct as Lang.Number, u as Lang.Float) as Void {
        var pen = Math.max(1, Math.round(1.4 * u).toNumber());
        dc.setColor(COLOR_GREY, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(pen);
        dc.drawRoundedRectangle(x, y, w, h, h / 4);
        dc.fillRectangle(x + w + pen, y + h / 4, pen + 1, h / 2);
        if (pct > 0) {
            var innerW = w - (pen * 2 + 2);
            var fillW = Math.round(innerW * Math.min(pct, 100) / 100.0).toNumber();
            if (fillW > 0) {
                var fillColor = (pct <= 20) ? COLOR_PEACH : COLOR_SAIL;
                dc.setColor(fillColor, Graphics.COLOR_TRANSPARENT);
                dc.fillRectangle(x + pen + 1, y + pen + 1, fillW, h - (pen * 2 + 2));
            }
        }
        dc.setPenWidth(1);
    }

    private function drawHeart(dc as Graphics.Dc, x as Lang.Number, y as Lang.Number, size as Lang.Number, color as Lang.Number) as Void {
        var r = size / 4;
        if (r < 1) {
            r = 1;
        }
        var cy = y - r / 2;
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(x - r, cy, r);
        dc.fillCircle(x + r, cy, r);
        var pts = [
            new Graphics.Point2D(x - (2 * r), cy + r / 2),
            new Graphics.Point2D(x + (2 * r), cy + r / 2),
            new Graphics.Point2D(x, cy + (r * 5) / 2)
        ];
        dc.fillPolygon(pts);
    }

    // Original ERC "gauge-person" Body Battery mark: open arc + head dot + V arms + torso stroke.
    private function drawBodyBatteryIcon(dc as Graphics.Dc, cx as Lang.Number, cy as Lang.Number, size as Lang.Number, color as Lang.Number, u as Lang.Float) as Void {
        var r = size / 2;
        var pen = Math.max(1, Math.round(2.4 * u).toNumber());
        dc.setPenWidth(pen);
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        // 7:30 (225°) clockwise through the top to 4:30 (-45°) — gap at the bottom.
        drawClockwiseArc(dc, cx, cy, r, 225.0, 270.0);

        var k = size.toFloat() / 25.0;
        // head dot
        var headCy = cy - Math.round(6.2 * k).toNumber();
        var headR = Math.max(1, Math.round(3.1 * k).toNumber());
        dc.fillCircle(cx, headCy, headR);
        // V arms
        var armX = Math.round(6.0 * k).toNumber();
        var armY = cy - Math.round(1.2 * k).toNumber();
        var armTipY = cy + Math.round(2.8 * k).toNumber();
        dc.drawLine(cx - armX, armY, cx, armTipY);
        dc.drawLine(cx, armTipY, cx + armX, armY);
        // torso stroke
        var torsoTop = cy + Math.round(2.4 * k).toNumber();
        var torsoBottom = cy + Math.round(7.2 * k).toNumber();
        dc.drawLine(cx, torsoTop, cx, torsoBottom);
        dc.setPenWidth(1);
    }

    // Original ERC recovery mark: circle + plus.
    private function drawRecoveryIcon(dc as Graphics.Dc, cx as Lang.Number, cy as Lang.Number, r as Lang.Number, color as Lang.Number, u as Lang.Float) as Void {
        var pen = Math.max(1, Math.round(2.5 * u).toNumber());
        dc.setPenWidth(pen);
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(cx, cy, r);
        var pl = Math.round(6.8 * u).toNumber();
        dc.drawLine(cx - pl, cy, cx + pl, cy);
        dc.drawLine(cx, cy - pl, cx, cy + pl);
        dc.setPenWidth(1);
    }
}
