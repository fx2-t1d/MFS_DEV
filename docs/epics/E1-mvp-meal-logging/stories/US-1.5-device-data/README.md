# US-1.5 Device data: Dexcom G7, FreeStyle Libre 3 and Omnipod DASH

[← E1 MVP: low-effort meal logging](../../README.md)

**Status:** In progress. LoopKit, G7SensorKit, OmnipodKit and RileyLinkKit are pinned submodules, linked into the MFS target, and build in CI.

Read-only access to glucose and pod history. No insulin commands. FreeStyle Libre 3
LibreLoop pairs directly with the sensor using NFC and Bluetooth; Apple Health and
the official Libre app are not used.

## Tasks
- [T-1.5.1 Read glucose from a Dexcom G7](tasks/T-1.5.1-read-g7-glucose.md)
- [T-1.5.2 Read Omnipod DASH history](tasks/T-1.5.2-read-omnipod-history.md)
- [T-1.5.3 Capture basal and bolus history](tasks/T-1.5.3-capture-basal-and-bolus-history.md)
- [T-1.5.4 Safety protocols](tasks/T-1.5.4-safety-protocols.md)
