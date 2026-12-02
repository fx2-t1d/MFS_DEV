// Adapter between the MFS prediction API (docs/PREDICTION_API.md) and oref0's determine-basal.
// Only the predicted glucose curves (predBGs) are read from determine-basal's answer.
// Its temp basal and microbolus suggestions are discarded; nothing here can deliver insulin.
//
// Approximations, because the request carries only boluses, meals and glucose:
//  - IOB counts boluses only; there is no temp basal history, so "IOB with zero temp" equals IOB.
//  - Carbs on board decay linearly over 3 h from the logged meal time.
//  - Autosens ratio is 1.

var OREF_CARB_ABSORPTION_MINUTES = 180;
var OREF_STEP_SECONDS = 300;

if (typeof console === "undefined") { var console = { error: function () {}, log: function () {} }; }

function orefError(message) { return JSON.stringify({ error: message }); }

function orefAverageDelta(readings, nowT, minAge, maxAge) {
  var now = readings[readings.length - 1];
  var sum = 0, count = 0;
  for (var i = readings.length - 2; i >= 0; i--) {
    var ageMin = (nowT - readings[i].t) / 60;
    if (ageMin > maxAge) break;
    if (ageMin >= minAge) { sum += (now.mgdl - readings[i].mgdl) / ageMin * 5; count++; }
  }
  return count ? sum / count : 0;
}

function orefProfile(p, variant) {
  var smb = variant === "oref1";
  return {
    max_iob: 3, sens: p.isf, carb_ratio: p.carbRatio, current_basal: p.basal,
    max_daily_basal: p.basal, max_basal: Math.max(p.basal * 4, 1),
    min_bg: p.target, max_bg: p.target, target_bg: p.target,
    dia: p.dia, curve: "rapid-acting", out_units: "mg/dL",
    min_5m_carbimpact: 8, maxCOB: 120, remainingCarbsCap: 90, remainingCarbsFraction: 1,
    carbsReqThreshold: 1, autosens_max: 1.2, autosens_min: 0.7,
    sensitivity_raises_target: true, resistance_lowers_target: false,
    exercise_mode: false, high_temptarget_raises_sensitivity: false, low_temptarget_lowers_sensitivity: false,
    temptargetSet: false, half_basal_exercise_target: 160, adv_target_adjustments: false,
    skip_neutral_temps: false, bolussnooze_dia_divisor: 2, noisyCGMTargetMultiplier: 1.3,
    A52_risk_enable: false, offline_hotspot: false, maxSMBBasalMinutes: 30, maxUAMSMBBasalMinutes: 30,
    enableUAM: smb, enableSMB_always: false, enableSMB_with_COB: smb, enableSMB_with_temptarget: false,
    enableSMB_after_carbs: smb, enableSMB_high_bg: false, allowSMB_with_high_temptarget: false,
    SMBInterval: 3, use_bolus_snooze: true
  };
}

function predict(requestJSON) {
  var r = JSON.parse(requestJSON);
  var p = r.profile;
  if (!p) return orefError("oref needs an insulin profile (sensitivity, carb ratio, basal, target). Set one under Manage > Insulin profiles.");
  if (!(p.isf > 0) || !(p.carbRatio > 0) || !(p.basal >= 0) || !(p.target > 0)) {
    return orefError("oref needs sensitivity, carb ratio, basal and target in the main insulin profile.");
  }
  var variant = (typeof OREF_VARIANT === "undefined") ? "oref0" : OREF_VARIANT;
  var readings = r.readings;
  if (!readings.length) return orefError("no glucose readings");
  var now = readings[readings.length - 1];
  var nowMs = r.time * 1000;

  var glucoseStatus = {
    glucose: now.mgdl, date: nowMs, noise: 0,
    delta: orefAverageDelta(readings, r.time, 2.5, 7.5),
    short_avgdelta: orefAverageDelta(readings, r.time, 2.5, 17.5),
    long_avgdelta: orefAverageDelta(readings, r.time, 17.5, 42.5)
  };

  var profile = orefProfile(p, variant);
  var iobCalc = __orefRequire("calculate");
  var iobTotal = __orefRequire("total");
  var treatments = r.doses.map(function (d) { return { insulin: d.units, date: d.t * 1000 }; });
  var iobData = [];
  for (var i = 0; i < 48; i++) {
    var tick = iobTotal({ calculate: iobCalc, treatments: treatments, profile: profile }, new Date(nowMs + i * OREF_STEP_SECONDS * 1000));
    tick.iobWithZeroTemp = { iob: tick.iob, activity: tick.activity, basaliob: 0, bolusiob: tick.bolusiob, netbasalinsulin: 0, bolusinsulin: tick.bolusinsulin, time: tick.time };
    tick.bolussnooze = 0;
    iobData.push(tick);
  }

  var carbs = 0, cob = 0, lastCarbTime = 0;
  r.foods.forEach(function (f) {
    var grams = f.carbs || 0;
    var ageMin = (r.time - f.t) / 60;
    if (grams <= 0 || ageMin < 0 || ageMin > 360) return;
    carbs += grams;
    cob += grams * Math.max(0, 1 - ageMin / OREF_CARB_ABSORPTION_MINUTES);
    lastCarbTime = Math.max(lastCarbTime, f.t * 1000);
  });
  var mealData = { carbs: carbs, mealCOB: cob, lastCarbTime: lastCarbTime, currentDeviation: 0, slopeFromMaxDeviation: 0, slopeFromMinDeviation: 999 };

  var determineBasal = __orefRequire("determine-basal");
  var tempBasal = __orefRequire("basal-set-temp");
  var result = determineBasal(glucoseStatus, { duration: 0, rate: 0, temp: "absolute" }, iobData, profile,
                              { ratio: 1 }, mealData, tempBasal, variant === "oref1", null, new Date(nowMs));
  if (!result || result.error) return orefError((result && result.error) || "oref returned nothing");
  var preds = result.predBGs;
  if (!preds) return orefError("oref returned no glucose predictions" + (result.reason ? ": " + result.reason : ""));

  var maxPoints = Math.floor(r.horizon / OREF_STEP_SECONDS);
  var series = [];
  ["IOB", "COB", "UAM", "ZT"].forEach(function (name) {
    var values = preds[name];
    if (!values || values.length < 2) return;
    var points = [];
    for (var k = 1; k < values.length && k <= maxPoints; k++) {
      points.push({ t: r.time + k * OREF_STEP_SECONDS, mgdl: values[k] });
    }
    if (points.length) series.push({ name: name, points: points });
  });
  if (!series.length) return orefError("oref returned no usable prediction curves");
  return JSON.stringify({ version: 1, series: series });
}
