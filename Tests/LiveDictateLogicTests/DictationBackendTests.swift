import Testing
@testable import LiveDictateLogic

/// Settings › Recognition › "Dictation runs on".
@Suite struct DictationBackendTests {
    @Test func cpuByDefaultForEveryoneEvenExistingUsers() {
        #expect(DictationBackend.default == .cpu)
        #expect(DictationBackend(stored: nil) == .cpu, "an existing user has no stored value: CPU")
        #expect(DictationBackend(stored: "") == .cpu)
        #expect(DictationBackend(stored: "vulkan") == .cpu, "an unknown value: the default")
        #expect(DictationBackend(stored: "metal") == .metal)
        #expect(DictationBackend(stored: "cpu") == .cpu)
    }

    @Test func backendNamesAreAudioCpps() {
        #expect(DictationBackend.cpu.backendName == "cpu")
        #expect(DictationBackend.metal.backendName == "metal")
        #expect(DictationBackend.allCases == [.cpu, .metal], "the order of the picker")
    }

    @Test func phraseFixesStayOnMetal() {
        #expect(DictationOfflineBackend.phraseFix == "metal")
    }
}
