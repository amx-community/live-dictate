// The pure logic (TypingPlan, PhraseLedger, Hotkey, …) lives in LiveDictateLogic
// so its tests run without the C API; the app and the probe keep importing
// LiveDictateCore alone.
@_exported import LiveDictateLogic
