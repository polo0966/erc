using Toybox.Application as App;
using Toybox.Background;
using Toybox.Lang;
using Toybox.System;
using Toybox.Time;
using Toybox.WatchUi as Ui;

// ERC (EcoDelta Running Crew) watch face application entry point.
//
// Responsibilities:
//  - Registers a 30-minute temporal background event (Background permission)
//  - Keeps the last "watch-summary" payload from the Supabase Edge Function
//  - Pushes background payloads into app storage and refreshes the watch face
class ERCWatchFaceApp extends App.AppBase {
    private const STORAGE_KEY = "ercWatchSummary";

    private var mSummary as Lang.Dictionary? = null;

    function initialize() {
        AppBase.initialize();
    }

    function onStart(state) as Void {
        var cached = App.Storage.getValue(STORAGE_KEY);
        if (cached instanceof Lang.Dictionary) {
            mSummary = cached as Lang.Dictionary;
        }
    }

    function onStop(state) as Void {
    }

    function getInitialView() {
        scheduleSync();
        return [new ERCWatchFaceView()];
    }

    function getServiceDelegate() {
        return [new ERCBackgroundService()];
    }

    // Called by the system with whatever ERCBackgroundService passed to Background.exit().
    // On error the background service passes a negative Number (or an HTTP status code),
    // in which case the previous cached summary is kept on screen.
    function onBackgroundData(data) as Void {
        if (!(data instanceof Lang.Dictionary)) {
            return;
        }
        var summary = data as Lang.Dictionary;
        mSummary = summary;
        App.Storage.setValue(STORAGE_KEY, summary);
        Ui.requestUpdate();
    }

    // Settings changed from Garmin Connect: reschedule sync and redraw with new goal/URL.
    function onSettingsChanged() as Void {
        scheduleSync();
        Ui.requestUpdate();
    }

    function getSummary() as Lang.Dictionary? {
        return mSummary;
    }

    // Ask the system to wake the background service every 30 minutes.
    private function scheduleSync() as Void {
        if ((Toybox has :Background) && (Toybox.System has :ServiceDelegate)) {
            Background.registerForTemporalEvent(new Time.Duration(30 * 60));
        }
    }
}
