/// One pane of the Settings window, in toolbar order. The app gives each its
/// label, SF Symbol and view (SettingsWindow.swift); the window, the toolbar,
/// the remembered selection and the relabelling on a language switch follow
/// from `allCases`. The raw value is stored as the pane shown last.
public enum SettingsTab: String, CaseIterable, Sendable {
    case general, recognition, models, speakers, corrections, recordings
}
