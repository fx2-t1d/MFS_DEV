// Runs the built bundle in Node with a sample request, as a check that the adapter works.
//   node tools/oref/build.js /tmp/oref0 && node tools/oref/test.js
const fs = require("fs");
const vm = require("vm");
const assert = require("assert");

const source = fs.readFileSync(__dirname + "/oref.bundle.js", "utf8");

function run(variant, request) {
  const context = vm.createContext({ OREF_VARIANT: variant });
  vm.runInContext(source, context);
  return JSON.parse(context.predict(JSON.stringify(request)));
}

const t0 = 1700000000;
const readings = [];
for (let i = 24; i >= 0; i--) readings.push({ t: t0 - i * 300, mgdl: 110 + (24 - i) * 1 });
const base = {
  version: 1, time: t0, horizon: 7200, step: 300, readings, foods: [], doses: [],
  profile: { isf: 50, carbRatio: 10, basal: 1, target: 100, dia: 5 },
};

for (const variant of ["oref0", "oref1"]) {
  const plain = run(variant, base);
  assert.ok(plain.series && plain.series.length > 0, variant + ": " + JSON.stringify(plain));
  assert.ok(plain.series.every((s) => s.points.every((p) => Number.isFinite(p.mgdl))));
  assert.ok(plain.series[0].points[0].t > t0);
  console.log(variant, "no meal:", plain.series.map((s) => `${s.name}[${s.points.length}] end ${s.points.at(-1).mgdl}`).join(", "));

  const meal = run(variant, { ...base, foods: [{ t: t0 - 600, carbs: 40, protein: 10, fat: 5 }] });
  const dosed = run(variant, { ...base, doses: [{ t: t0 - 600, units: 4 }] });
  const end = (r, name) => (r.series.find((s) => s.name === name) || r.series[0]).points.at(-1).mgdl;
  assert.ok(end(dosed, "IOB") < end(plain, "IOB"), "insulin should lower the IOB curve");
  console.log(variant, "meal:", meal.series.map((s) => s.name + " " + end(meal, s.name)).join(", "));
}

assert.ok(run("oref0", { ...base, profile: undefined }).error, "missing profile must be an error");
console.log("ok");
