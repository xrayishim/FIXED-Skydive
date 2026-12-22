import sys
import unittest
from island_geometry import IslandMask, clamp_position


class GeometryTests(unittest.TestCase):
    def test_clamps_entire_window_to_primary_screen(self):
        self.assertEqual(clamp_position(640,18,420,364,1280,800),(430,18))
        self.assertEqual(clamp_position(-10,-10,374,70,1280,800),(0,0))
        self.assertEqual(clamp_position(9999,9999,420,568,1280,800),(860,232))

    def test_protects_old_new_and_intermediate_positions_until_settled(self):
        mask=IslandMask()
        self.assertTrue(mask.move((10,10,430,580),10))
        self.assertTrue(mask.move((30,10,404,80),10.1))
        self.assertEqual(mask.area(10.2),(10,10,430,580))
        self.assertTrue(mask.move((100,100,474,170),10.3))
        self.assertEqual(mask.area(10.4),(10,10,474,580))
        self.assertEqual(mask.area(10.9),(100,100,474,170))

    def test_idle_position_does_not_extend_repaint_window(self):
        mask=IslandMask()
        bounds=(0,0,374,70)
        self.assertTrue(mask.move(bounds,1))
        self.assertFalse(mask.move(bounds,1.1))
        self.assertEqual(mask.settle_at,1.45)
        self.assertEqual(mask.area(2),bounds)


@unittest.skipUnless(sys.platform=="win32","Windows UI smoke test")
class WindowsUISmoke(unittest.TestCase):
    def test_expand_collapse_stop_without_network(self):
        import tkinter as tk
        from unittest.mock import patch
        from app import CompanionWindow
        try:
            root=tk.Tk()
        except tk.TclError:
            self.skipTest("No interactive Tk desktop on runner")
        try:
            with patch("app.discover",return_value=["192.168.1.2"]):
                view=CompanionWindow(root)
            self.assertEqual(view.state,"off")
            self.assertTrue(view.expanded)
            # Simulate a local bridge connection without opening a listener,
            # sharing a screen, or executing computer input.
            view.bridge.arm()
            # Use the real start transition so the lease has a valid last_seen.
            with patch.object(view.bridge.desktop,"unlocked",return_value=True):
                session=view.bridge.start()["session"]
            view.state="pair"
            view.update()
            self.assertFalse(view.expanded)
            self.assertEqual(view.state,"active")
            self.assertEqual(view.size,(374,70))
            view.toggle(True)
            self.assertEqual(view.size,(420,326))
            self.assertEqual(view.bridge.session,session)
            view.toggle(False)
            self.assertEqual(view.bridge.session,session)
            view.stop()
            self.assertEqual(view.state,"off")
            self.assertIsNone(view.bridge.session)
            self.assertEqual(view.bridge.arm_until,0)
        finally:
            root.destroy()

    def test_remembered_ready_then_reconnect(self):
        import tkinter as tk
        from unittest.mock import patch
        from app import CompanionWindow
        try:
            root=tk.Tk()
        except tk.TclError:
            self.skipTest("No interactive Tk desktop on runner")
        try:
            with patch("app.discover",return_value=["192.168.1.2"]):
                view=CompanionWindow(root)
            view.bridge.arm(remember=True)
            view.state="pair"
            with patch.object(view.bridge.desktop,"unlocked",return_value=True):
                first=view.bridge.start()["session"]
                view.update()
                self.assertEqual(view.state,"active")
                view.bridge.stop_session(first)
                view.update()
                self.assertEqual(view.state,"ready")
                self.assertFalse(view.expanded)
                view.toggle(True)
                self.assertEqual(view.size,(420,326))
                second=view.bridge.start()["session"]
                view.update()
                self.assertEqual(view.state,"active")
                self.assertEqual(view.shown_session,second)
            view.stop()
            self.assertEqual(view.state,"off")
            self.assertFalse(view.bridge.remember)
        finally:
            root.destroy()


if __name__=="__main__":
    unittest.main()
