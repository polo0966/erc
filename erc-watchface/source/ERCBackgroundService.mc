using Toybox.Application as App;
using Toybox.Background;
using Toybox.Communications;
using Toybox.Lang;
using Toybox.System;
using Toybox.Time;

// Background service delegate (32 KB heap, at most 30 seconds per run).
//
// Every 30 minutes it calls:
//     GET {apiBaseUrl}?key={watchApiKey}
// and expects JSON:
//     { "monthly_km": 65.5, "rank": 12, "total_members": 28, "name": "..." }
//
// Only the values the watch face needs are forwarded through Background.exit().
(:background)
class ERCBackgroundService extends System.ServiceDelegate {
    function initialize() {
        System.ServiceDelegate.initialize();
    }

    function onTemporalEvent() as Void {
        var apiKey = App.Properties.getValue("watchApiKey");
        var baseUrl = App.Properties.getValue("apiBaseUrl");

        var key = "";
        var base = "";
        if (apiKey instanceof Lang.String) {
            key = apiKey as Lang.String;
        }
        if (baseUrl instanceof Lang.String) {
            base = baseUrl as Lang.String;
        }

        // Settings not configured yet — nothing to fetch.
        if (key.length() == 0 || base.length() == 0) {
            Background.exit(-1);
            return;
        }

        var url = base + "?key=" + key;
        var options = {
            :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON,
            :headers => {
                "Accept" => "application/json"
            }
        };

        try {
            Communications.makeWebRequest(url, null, options, method(:onReceive));
        } catch (e) {
            Background.exit(-2);
        }
    }

    function onReceive(responseCode, data) as Void {
        if (responseCode != 200) {
            // HTTP error status (e.g. 401 invalid key, 404 route missing) goes back as-is.
            Background.exit(responseCode);
            return;
        }
        if (data == null || !(data instanceof Lang.Dictionary)) {
            Background.exit(-3);
            return;
        }

        var dict = data as Lang.Dictionary;
        var payload = {};

        var km = dict.get("monthly_km");
        if (km != null) {
            var kmFloat = km.toString().toFloat();
            if (kmFloat != null) {
                payload.put("monthly_km", kmFloat);
            }
        }

        var rank = dict.get("rank");
        if (rank != null) {
            var rankNum = rank.toString().toNumber();
            if (rankNum != null) {
                payload.put("rank", rankNum);
            }
        }

        var total = dict.get("total_members");
        if (total != null) {
            var totalNum = total.toString().toNumber();
            if (totalNum != null) {
                payload.put("total_members", totalNum);
            }
        }

        var name = dict.get("name");
        if (name instanceof Lang.String) {
            payload.put("name", name);
        }

        if (payload.size() == 0) {
            Background.exit(-4);
            return;
        }

        payload.put("updated_at", Time.now().value());
        Background.exit(payload);
    }
}
