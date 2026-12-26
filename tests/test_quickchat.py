import pathlib
import unittest


class QuickChatRoute(unittest.TestCase):
    def test_both_commands_queue_for_v3_without_finder_or_dialogues(self):
        sources = pathlib.Path(__file__).resolve().parents[1] / "Sources"
        self.assertIn("onBothCommands: { QuickChat.captureForPushkin() }",
                      (sources / "main.swift").read_text())
        route = (sources / "QuickChat.swift").read_text()
        self.assertIn('let bundleID = "io.kingdoms.v3"', route)
        self.assertIn("urlForApplication(withBundleIdentifier: bundleID)", route)
        self.assertLess(route.index("png.write(to: file"), route.index("openApplication(at:"))
        self.assertIn("notice(", route)
        for forbidden in ("com.kingdoms.desktop", "activateFileViewerSelecting",
                          "selectFile(", "revealPending", "NSSavePanel", "runModal",
                          "NSAlert", "presentError", "Process(", "removeItem("):
            self.assertNotIn(forbidden, route)
