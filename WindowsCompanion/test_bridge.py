import unittest
from bridge import ranked_addresses, Bridge, Rejected, local_ipv4, pairing_string, ARM_SECONDS, LEASE_SECONDS, REMEMBER_SECONDS

class Desktop:
    def __init__(self):
        self.actions=[]; self.open=True; self.allowed=True
    def unlocked(self): return self.open
    def input_allowed(self, kind): return self.allowed
    def size(self): return (1920,1080)
    def capture(self, area): return b"fake-jpeg",self.size()
    def browser(self,*args): self.actions.append(("browser",args))
    def click(self, *args): self.actions.append(("click",args))
    def drag(self, *args): self.actions.append(("drag",args))
    def scroll(self, *args): self.actions.append(("scroll",args))
    def text(self, *args): self.actions.append(("text",args))
    def key(self, *args): self.actions.append(("key",args))
    def hotkey(self, *args): self.actions.append(("hotkey",args))

class BridgeTests(unittest.TestCase):
    def setUp(self):
        self.time=1000; self.desktop=Desktop()
        self.bridge=Bridge(self.desktop,now=lambda:self.time)
    def reject(self,status,fn,*args):
        with self.assertRaises(Rejected) as cm: fn(*args)
        self.assertEqual(cm.exception.status,status)
    def arm(self):
        b=self.bridge
        b.arm()
        self.auth="Bearer "+b.token
        b.check_token(self.auth)
    def start(self):
        self.arm()
        b=self.bridge
        self.session=b.start()["session"]
        b.capture_ready_at=self.time
        b.protected_area=(0,0,400,400)
        b.check_session(self.session)
    def frame(self): return self.bridge.screen()[1]
    def test_off_and_wrong_token(self):
        self.reject(403,self.bridge.check_token,"Bearer "+self.bridge.token)
        self.arm()
        self.reject(401,self.bridge.check_token,"Bearer invalid")
    def test_route(self):
        self.assertEqual(ranked_addresses(["bad","10.0.0.2","192.168.1.1","127.0.0.1"],"192.168.1.1"),["192.168.1.1","10.0.0.2"])
    def test_browser(self):
        self.start()
        action=dict(kind="browser",browser="chrome",query="cats & dogs",frame=self.frame())
        self.bridge.input(action)
        self.assertEqual(self.desktop.actions,[("browser",("chrome","https://www.google.com/search?q=cats+%26+dogs"))])
        self.reject(409,self.bridge.input,action)
        for value in ["file","cmd","powershell"]:
            self.reject(400,self.bridge.input,dict(action,browser=value,frame=self.frame()))
        self.reject(400,self.bridge.input,dict(action,query="a\nb",frame=self.frame()))
    def test_local_address(self):
        for ip in ["10.0.0.2","172.16.5.6","172.31.9.9","192.168.0.1"]:
            self.assertTrue(local_ipv4(ip))
        for ip in ["8.8.8.8","127.0.0.1","172.32.1.2","169.254.1.2","100.64.1.2"]:
            self.assertFalse(local_ipv4(ip))
    def test_qr_and_start(self):
        self.arm()
        b=self.bridge
        self.assertTrue(pairing_string("192.168.0.10","a"*64,b.token).startswith("skydivepc:"))
        self.assertEqual(len(b.start()["session"]),32)
        self.reject(425,b.screen)
        self.reject(409,b.start)
    def test_input_once(self):
        self.start()
        frame=self.frame()
        cmd={"frame":frame,"kind":"click","x":.5,"y":.5}
        self.assertEqual(self.bridge.input(cmd),{"ok":True})
        self.assertEqual(self.desktop.actions,[("click",((960,540),"left",1))])
        self.reject(409,self.bridge.input,cmd)
    def test_freshness_and_session(self):
        self.start()
        frame=self.frame()
        self.time+=4
        self.reject(409,self.bridge.input,{"frame":frame,"kind":"key","key":"enter"})
        self.reject(409,self.bridge.check_session,"wrong")
    def test_protected_and_invalid(self):
        self.start()
        for cmd,status in [
            ({"kind":"click","x":.05,"y":.05},403),
            ({"kind":"click","x":float("nan"),"y":.5},400),
            ({"kind":"click","x":True,"y":.5},400),
            ({"kind":"hotkey","keys":["win","r"]},400),
            ({"kind":"shell","text":"whoami"},400),
            ({"kind":"scroll","x":.5,"y":.5,"steps":99},400),
            ({"kind":"text","text":"line\ncommand"},400),
            ({"kind":"drag","x":.01,"y":.5,"toX":.5,"toY":.01},403),
        ]:
            self.reject(status,self.bridge.input,{"frame":self.frame(),**cmd})
        self.desktop.allowed=False
        self.reject(403,self.bridge.input,{"frame":self.frame(),"kind":"text","text":"hi"})
        self.assertFalse(self.desktop.actions)
    def test_stop_revokes(self):
        self.start()
        self.bridge.disarm()
        self.reject(401,self.bridge.check_token,self.auth)
        self.reject(409,self.bridge.check_session,self.session)
    def test_lease_and_arm_expiry(self):
        self.start()
        self.time+=LEASE_SECONDS+1
        self.reject(403,self.bridge.check_token,self.auth)
        self.assertIsNone(self.bridge.session)
        self.arm()
        self.time+=ARM_SECONDS+1
        self.reject(403,self.bridge.check_token,self.auth)
    def remembered(self):
        b=self.bridge
        b.arm(remember=True)
        bootstrap="Bearer "+b.token
        b.check_token(bootstrap)
        first=b.start()
        auth="Bearer "+first["reconnect_token"]
        self.assertNotEqual(auth,bootstrap)
        self.reject(401,b.check_token,bootstrap)
        b.check_token(auth)
        return auth,first["session"]

    def test_remembered_pairing_reconnect_and_revoke(self):
        b=self.bridge
        auth,old=self.remembered()
        self.reject(409,b.start)
        b.stop_session(old)
        self.assertIsNone(b.session)
        self.assertEqual(b.arm_until,self.time+REMEMBER_SECONDS)
        self.reject(409,b.check_session,old)
        b.check_token(auth)
        new=b.start()
        self.assertNotIn("reconnect_token",new)
        self.assertNotEqual(new["session"],old)
        self.reject(425,b.screen)
        self.reject(409,b.stop_session,old)
        self.assertEqual(b.session,new["session"])
        b.disarm()
        self.reject(401,b.check_token,auth)

    def test_remembered_session_and_window_expiry(self):
        b=self.bridge
        auth,old=self.remembered()
        self.time+=LEASE_SECONDS+1
        b.check_token(auth)
        self.assertIsNone(b.session)
        new=b.start()["session"]
        # Keep the lease alive while the independent session timer expires.
        for _ in range(ARM_SECONDS//30):
            self.time+=30
            b.tick()
            if b.session:
                b.check_session(new)
        self.assertIsNone(b.session)
        b.check_token(auth)
        self.time=1000+REMEMBER_SECONDS
        self.reject(403,b.check_token,auth)
        self.assertFalse(b.remember)

    def test_remembered_stale_input_and_locked_pc(self):
        b=self.bridge
        auth,old=self.remembered()
        b.capture_ready_at=self.time
        b.protected_area=(0,0,400,400)
        frame=self.frame()
        b.stop_session(old)
        self.desktop.open=False
        self.reject(403,b.start)
        self.desktop.open=True
        new=b.start()["session"]
        self.reject(409,b.check_session,old)
        self.reject(409,b.input,{"frame":frame,"kind":"key","key":"enter"})
        self.desktop.open=False
        self.reject(403,b.check_session,new)
        self.reject(401,b.check_token,auth)

    def test_lock_screen(self):
        self.start()
        self.desktop.open=False
        self.reject(403,self.bridge.check_session,self.session)
        self.assertIsNone(self.bridge.session)

if __name__=="__main__": unittest.main()
