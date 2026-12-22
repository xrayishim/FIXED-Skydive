"""Run as the signed-in Windows user, not administrator or service."""
import ctypes
import os
import io
import socket
import tempfile
import threading
from pathlib import Path
import tkinter as tk
from tkinter import messagebox, ttk
import pyautogui as mouse
from PIL import ImageGrab, ImageTk, ImageDraw
import qrcode
from island_geometry import IslandMask, clamp_position
from bridge import Bridge, LocalServer, handler_for, make_certificate, pairing_string, local_ipv4, ranked_addresses, PORT

# Match screen-capture pixels to input coordinates, even at non-100% scaling.
try: ctypes.windll.user32.SetProcessDPIAware()
except Exception: pass
mouse.FAILSAFE = True
mouse.PAUSE = 0.04

class Desktop:
    def unlocked(self):
        # Limit to the regular interactive input desktop. No lock screen/UAC.
        user32 = ctypes.windll.user32
        user32.OpenInputDesktop.restype = ctypes.c_void_p
        user32.GetUserObjectInformationW.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p, ctypes.c_uint, ctypes.c_void_p]
        user32.CloseDesktop.argtypes = [ctypes.c_void_p]
        handle = user32.OpenInputDesktop(0, False, 0x0001)
        if not handle: return False
        try:
            name=ctypes.create_unicode_buffer(128)
            count=ctypes.c_uint()
            return bool(user32.GetUserObjectInformationW(handle,2,name,ctypes.sizeof(name),ctypes.byref(count))) and name.value.lower()=="default"
        finally: user32.CloseDesktop(handle)
    def size(self): return tuple(mouse.size())
    def input_allowed(self, kind):
        # Do not type or send shortcuts into the companion or a console window.
        user32 = ctypes.windll.user32
        user32.GetForegroundWindow.restype = ctypes.c_void_p
        hwnd = user32.GetForegroundWindow()
        if not hwnd: return False
        pid = ctypes.c_ulong()
        user32.GetWindowThreadProcessId.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_ulong)]
        user32.GetWindowThreadProcessId(hwnd,ctypes.byref(pid))
        title = ctypes.create_unicode_buffer(512)
        cls = ctypes.create_unicode_buffer(128)
        user32.GetWindowTextW.argtypes = [ctypes.c_void_p,ctypes.c_wchar_p,ctypes.c_int]
        user32.GetClassNameW.argtypes = [ctypes.c_void_p,ctypes.c_wchar_p,ctypes.c_int]
        user32.GetWindowTextW(hwnd,title,512); user32.GetClassNameW(hwnd,cls,128)
        name = (title.value+" "+cls.value).lower()
        if pid.value == os.getpid(): return kind in ("click","browser")
        if any(word in name for word in ("consolewindowclass","cascadia_hosting_window_class","powershell","command prompt","registry editor","windows terminal")):
            return False
        return True
    def capture(self, protected_area):
        if not self.unlocked(): raise RuntimeError("Desktop locked")
        w,h=self.size()
        image=ImageGrab.grab(bbox=(0,0,w,h),all_screens=False).convert("RGB")
        # The pairing/stop panel is never shared, even during window repaint.
        ImageDraw.Draw(image).rectangle(protected_area,fill=(34,40,50))
        image.thumbnail((1280, 1280))
        # WebRTC requires even dimensions. Maintain the same aspect closely.
        if image.width%2 or image.height%2:
            image=image.resize((image.width//2*2,image.height//2*2))
        stream=io.BytesIO(); image.save(stream,format="JPEG",quality=82)
        return stream.getvalue(), (w,h)
    def browser(self,browser,url):
        if browser == "chrome":
            import subprocess
            for folder in ("ProgramFiles","ProgramFiles(x86)","LOCALAPPDATA"):
                if not os.getenv(folder): continue
                exe = Path(os.environ[folder]) / "Google/Chrome/Application/chrome.exe"
                if exe.is_file():
                    subprocess.Popen([str(exe),url],shell=False)
                    return
        os.startfile(url)
    def click(self,p,button,count): mouse.click(*p,clicks=count,interval=.10,button=button)
    def drag(self,a,b):
        mouse.moveTo(*a)
        try: mouse.dragTo(*b,duration=.35,button="left")
        finally: mouse.mouseUp(button="left")
    def scroll(self,p,steps):
        mouse.moveTo(*p);mouse.scroll(steps)
    def text(self,s): mouse.write(s,interval=.005)
    def key(self,key): mouse.press({"return":"enter","escape":"esc"}.get(key,key))
    def hotkey(self,keys): mouse.hotkey(*keys)

def discover():
    addresses=set()
    preferred=None
    try:
        with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1",9)) # Routing lookup, no data is sent.
            preferred=s.getsockname()[0]
            addresses.add(preferred)
    except OSError: pass
    try: addresses.update(socket.gethostbyname_ex(socket.gethostname())[2])
    except OSError: pass
    return ranked_addresses(addresses,preferred)


# The expanded panel echoes Skydive's pale-blue iPhone palette; the compact
# window is an original navy status capsule. Neither mode hides remote access.
BG = "#eaf2ff"
CARD = "#ffffff"
INK = "#182b46"
MUTED = "#59718e"
BLUE = "#2864e8"
NAVY = "#132a47"
GREEN = "#1caa82"
RED = "#bc3049"
KEY = "#ff00ff"


class CompanionWindow:
    def __init__(self, root):
        self.root = root
        self.root.title("Skydive PC Companion")
        self.root.resizable(False, False)
        self.root.overrideredirect(True)
        self.root.attributes("-topmost", True)
        try:
            self.root.configure(bg=KEY)
            self.root.attributes("-transparentcolor", KEY)
            self.clear_color = KEY
        except tk.TclError:
            self.clear_color = BG
            self.root.configure(bg=BG)
        self.canvas = tk.Canvas(root, bg=self.clear_color, highlightthickness=0, bd=0)
        self.canvas.pack(fill="both", expand=True)
        self.bridge = Bridge(Desktop())
        self.server = self.temp = None
        self.fingerprint = ""
        self.addresses = discover()
        self.selected = tk.StringVar(value=self.addresses[0] if self.addresses else "")
        self.bound_address = ""
        self.shown_token = None
        self.shown_session = None
        self.remember_choice = tk.BooleanVar(value=False)
        self.qr_photo = None
        self.state = "off"
        self.expanded = True
        self.closed = False
        self.center = self.root.winfo_screenwidth() / 2
        self.top = 18
        self.size = (420, 414)
        self.mask = IslandMask()
        self.controls = []
        self.timer_item = None
        self.status_item = None
        self.status_text = ""
        self.drag = None
        self.last_second = None
        self.root.protocol("WM_DELETE_WINDOW", self.close)
        self.root.bind("<Alt-F4>", lambda _e: self.close())
        self.root.bind("<Escape>", lambda _e: self.toggle(False))
        self.draw()
        self.update()

    def text(self, x, y, value, size=14, color=INK, weight="normal", anchor="nw", **kwargs):
        return self.canvas.create_text(x,y,text=value,font=("Segoe UI",-size,weight),
            fill=color,anchor=anchor,**kwargs)

    def round_rect(self, x, y, w, h, radius, color, outline=None):
        r = min(radius,w/2,h/2)
        points = [x+r,y,x+r,y,x+w-r,y,x+w-r,y,x+w,y,x+w,y+r,x+w,y+r,
                  x+w,y+h-r,x+w,y+h-r,x+w,y+h,x+w-r,y+h,x+w-r,y+h,
                  x+r,y+h,x+r,y+h,x,y+h,x,y+h-r,x,y+h-r,x,y+r,x,y+r,x,y]
        return self.canvas.create_polygon(points,smooth=True,splinesteps=24,
            fill=color,outline=outline or color,width=1)

    def orb(self, x, y, radius, live=False):
        # Three layered arcs evoke the iPhone app's blue bloom without using
        # its artwork or implying a real microphone meter on the PC.
        for i,c in enumerate(("#5a97fc","#407deb","#2c60d7","#9ac4ff")):
            padding=i*radius*.18
            self.canvas.create_oval(x-radius+padding,y-radius+padding,
                                    x+radius-padding,y+radius-padding,
                                    fill=c,outline="")
        self.canvas.create_oval(x-radius*.27,y-radius*.27,x+radius*.27,y+radius*.27,
                                fill="#edf7ff",outline="")
        if live:
            self.canvas.create_oval(x+radius*.44,y+radius*.44,x+radius*.94,y+radius*.94,
                                    fill="#40e1b3",outline=NAVY,width=2)

    def button(self, x,y,w,h,label,command,background=BLUE,foreground="white",size=14):
        # Native buttons provide keyboard focus, enter/space activation and
        # visible accessibility labels, while the outer panel stays custom.
        b = tk.Button(self.canvas,text=label,command=command,bd=0,relief="flat",
            bg=background,fg=foreground,activebackground=background,activeforeground=foreground,
            font=("Segoe UI",-size,"bold"),cursor="hand2",highlightthickness=1,
            highlightcolor="#78b7ff",highlightbackground=background,takefocus=True)
        self.canvas.create_window(x,y,window=b,width=w,height=h,anchor="nw")
        self.controls.append(b)
        return b

    def position(self):
        # Keep the union of previous/new bounds masked throughout local
        # animation/drag and invalidate a stale frame before accepting input.
        w,h=self.size
        x,y=clamp_position(self.center,self.top,w,h,
            self.root.winfo_screenwidth(),self.root.winfo_screenheight())
        bounds=(max(0,x-8),max(0,y-8),x+w+8,y+h+8)
        with self.bridge.lock:
            changed=self.mask.move(bounds,self.bridge.now())
            if changed:
                self.bridge.protected_area=self.mask.area(self.bridge.now())
                self.bridge.frame=None
            self.root.geometry(f"{w}x{h}+{x}+{y}")
            self.root.update_idletasks()

    def drag_start(self, event):
        self.drag=(event.x_root,event.y_root,self.center,self.top)

    def drag_move(self, event):
        if self.drag is None:
            return
        x,y,c,t=self.drag
        self.center=max(0,min(self.root.winfo_screenwidth(),c+event.x_root-x))
        self.top=max(0,min(self.root.winfo_screenheight(),t+event.y_root-y))
        self.position()

    def drag_end(self, event):
        if self.drag is not None and not self.expanded:
            x,y,_,_=self.drag
            if abs(x-event.x_root)+abs(y-event.y_root)<5:
                self.drag=None
                self.toggle(True)
                return
        self.drag=None

    def toggle(self, expanded=None):
        self.expanded = not self.expanded if expanded is None else expanded
        self.draw()

    def clear(self):
        for widget in self.controls:
            widget.destroy()
        self.controls=[]
        self.canvas.delete("all")
        self.timer_item=None
        self.status_item=None

    def clear_clipboard(self):
        try:
            if self.root.clipboard_get().startswith("skydivepc:"):
                self.root.clipboard_clear()
        except tk.TclError:
            pass

    def draw(self):
        self.clear()
        # Header always remains a local drag target. In compact mode the stop
        # action has its own native button: no expansion or dialog required.
        if not self.expanded:
            self.size=(374,70)
            w,h=self.size
            self.position()
            self.round_rect(0,0,w-1,h-1,27,NAVY)
            self.orb(34,35,20,self.state=="active")
            self.text(64,14,"Skydive",15,"#edf6ff","bold")
            status={"off":"PC control off","pair":"Waiting for iPhone","ready":"Ready for iPhone","active":"Screen shared"}[self.state]
            self.text(64,35,status,12,"#a9c9ec")
            if self.state=="active":
                self.timer_item=self.text(224,35,"",12,"#a9c9ec",anchor="center")
                self.button(246,17,70,36,"Stop",self.stop,RED)
            elif self.state in ("pair","ready"):
                self.button(246,17,70,36,"Stop",self.stop,RED)
            self.button(324,17,36,36,"⌄",lambda:self.toggle(True),"#284767",size=20)
            # Background and text can be dragged; buttons retain their own events.
            self.canvas.addtag_all("drag")
            self.canvas.tag_bind("drag","<ButtonPress-1>",self.drag_start)
            self.canvas.tag_bind("drag","<B1-Motion>",self.drag_move)
            self.canvas.tag_bind("drag","<ButtonRelease-1>",self.drag_end)
            self.render_timer()
            return

        self.size=(420,{"off":414,"pair":568,"ready":326,"active":326}[self.state])
        w,h=self.size
        self.position()
        self.round_rect(0,0,w-1,h-1,24,BG)
        header=self.round_rect(12,12,396,64,19,NAVY)
        self.orb(46,44,19,self.state=="active")
        title=self.text(76,24,"Skydive",19,"#f4f8ff","bold")
        sub=self.text(77,48,"Windows companion",11,"#aecdf0")
        self.button(324,26,32,34,"−",lambda:self.toggle(False),"#284767",size=19)
        self.button(364,26,32,34,"×",self.close,"#284767",size=20)
        for item in (header,title,sub):
            for event,callback in (("<ButtonPress-1>",self.drag_start),("<B1-Motion>",self.drag_move),("<ButtonRelease-1>",self.drag_end)):
                self.canvas.tag_bind(item,event,callback)

        if self.state=="off":
            self.text(24,94,"Connect your iPhone",24,INK,"bold")
            self.text(24,130,"Choose your PC's local network address.",13,MUTED)
            self.round_rect(20,160,380,79,16,CARD)
            self.text(33,170,"NETWORK ADDRESS",11,MUTED,"bold")
            combo=ttk.Combobox(self.canvas,values=self.addresses,textvariable=self.selected,
                    state="readonly" if self.addresses else "disabled",font=("Segoe UI",-16))
            self.canvas.create_window(32,190,window=combo,anchor="nw",width=355,height=36)
            self.controls.append(combo)
            remember=tk.Checkbutton(self.canvas,text="Remember my iPhone (12 hours)",variable=self.remember_choice,
                bg=BG,fg=INK,activebackground=BG,selectcolor=CARD,
                font=("Segoe UI",-14),anchor="w",cursor="hand2")
            self.canvas.create_window(24,248,window=remember,anchor="nw",width=372,height=35)
            self.controls.append(remember)
            self.button(24,292,372,44,"Connect iPhone",self.arm)
            if not self.addresses:
                self.controls[-1].configure(state="disabled")
            self.text(24,350,"Your screen is not shared yet. Remembering is optional; keep the companion open on your private network.",12,MUTED,width=372)
        elif self.state=="pair":
            self.text(24,94,"Scan to pair",24,INK,"bold")
            self.text(24,129,"On your iPhone, open Skydive → Control Windows PC.",13,MUTED,width=380)
            self.round_rect(72,158,276,276,17,CARD)
            if self.qr_photo:
                self.canvas.create_image(210,296,image=self.qr_photo)
            self.text(24,445,"Keep the code private. It grants PC access.",12,MUTED)
            self.button(24,471,372,38,"Copy pairing code",self.copy_code,CARD,BLUE)
            self.button(24,514,372,40,"Cancel pairing",self.stop,RED)
        elif self.state=="ready":
            self.text(24,94,"Ready for your iPhone",24,INK,"bold")
            self.text(24,129,"Connect from Skydive without scanning again.",13,MUTED,width=375)
            self.round_rect(20,160,380,64,16,CARD)
            self.text(34,173,"NOT SHARING",11,GREEN,"bold")
            self.text(34,194,"Reconnect window",15,INK,"bold")
            self.timer_item=self.text(382,190,"",18,INK,"bold",anchor="e")
            self.button(24,238,372,44,"Turn off & forget iPhone",self.stop,RED)
            self.text(24,293,"Keep this window open. Stop revokes access.",12,MUTED,width=375)
        else:
            self.text(24,94,"PC control active",24,INK,"bold")
            self.text(24,129,"Your screen is available to the paired iPhone.",13,MUTED)
            self.round_rect(20,160,380,64,16,CARD)
            self.canvas.create_oval(35,178,45,188,fill=GREEN,outline="")
            self.text(54,172,"SCREEN SHARING",11,GREEN,"bold")
            self.text(54,191,"Local connection",15,INK,"bold")
            self.timer_item=self.text(382,190,"",18,INK,"bold",anchor="e")
            self.button(24,238,372,44,"Stop PC control",self.stop,RED)
            self.text(24,293,"Collapse to keep the status pill above other apps.",12,MUTED,width=375)
        self.render_timer()

    def render_timer(self):
        if self.timer_item is not None:
            deadline=self.bridge.session_until if self.state=="active" else self.bridge.arm_until
            remaining=max(0,int(deadline-self.bridge.now()))
            value=f"{remaining//60:02d}:{remaining%60:02d}" if self.state=="active" else f"{remaining//3600:d}h {(remaining%3600)//60:02d}m"
            self.canvas.itemconfigure(self.timer_item,text=value)

    def cleanup_server(self):
        if self.server:
            self.server.shutdown()
            self.server.server_close()
            self.server=None
        if self.temp:
            self.temp.cleanup()
            self.temp=None

    def stop(self):
        self.bridge.disarm()
        self.clear_clipboard()
        self.shown_token=None
        self.shown_session=None
        self.qr_photo=None
        self.state="off"
        # Keep idle capsule visible after a session is stopped.
        self.draw()

    def arm(self):
        if self.state!="off":
            return
        remember=self.remember_choice.get()
        duration=("Allow this paired iPhone to reconnect without another QR for up to 12 hours while the companion is open? Each session lasts up to 30 minutes. Stop on this PC revokes access." if remember else "Allow your paired iPhone to view and control this desktop for up to 30 minutes?")
        if not messagebox.askokcancel("Enable local PC control",
            duration+" Free mode processes voice and screen on iPhone. ChatGPT mode shares both with OpenAI. Keep sensitive screens closed.",
            parent=self.root):
            return
        try:
            self.cleanup_server()
            address=self.selected.get()
            if not local_ipv4(address):
                raise ValueError("Select a private IPv4 address.")
            self.temp=tempfile.TemporaryDirectory()
            ctx,self.fingerprint=make_certificate(address,Path(self.temp.name))
            self.server=LocalServer((address,PORT),handler_for(self.bridge))
            self.server.tls_context=ctx
            threading.Thread(target=self.server.serve_forever,daemon=True).start()
            self.bound_address=address
            self.bridge.arm(remember=remember)
            qr=qrcode.QRCode(box_size=1,border=4)
            qr.add_data(pairing_string(address,self.fingerprint,self.bridge.token,remember))
            qr.make(fit=True)
            # Integer modules, quiet zone intact. Never resample the QR.
            qr.box_size=max(1,254//(qr.modules_count+8))
            image=qr.make_image(fill_color="#15243a",back_color="#ffffff").convert("RGB")
            self.qr_photo=ImageTk.PhotoImage(image)
            self.shown_token=self.bridge.token
            self.state="pair"
            self.expanded=True
            self.draw()
        except Exception:
            self.bridge.disarm()
            self.cleanup_server()
            self.stop()
            messagebox.showerror("Could not start",
                "Check the private network address, firewall, or another running companion.",parent=self.root)

    def copy_code(self):
        with self.bridge.lock:
            if not self.shown_token or self.bridge.paired or self.bridge.now()>=self.bridge.arm_until:
                return
            self.root.clipboard_clear()
            self.root.clipboard_append(pairing_string(self.bound_address,self.fingerprint,self.shown_token,self.bridge.remember))
        # The button itself provides local confirmation without extra clutter.
        for button in self.controls:
            if isinstance(button,tk.Button) and button.cget("text")=="Copy pairing code":
                button.configure(text="Copied")

    def update(self):
        if self.closed:
            return
        with self.bridge.lock:
            self.bridge.tick()
            now=self.bridge.now()
            self.bridge.protected_area=self.mask.area(now)
            if self.bridge.session and self.bridge.session!=self.shown_session:
                # Remove the QR (and its old clipboard token) before capture,
                # including if a reconnect arrives between two UI ticks.
                self.shown_token=None
                self.qr_photo=None
                self.clear_clipboard()
                self.shown_session=self.bridge.session
                self.state="active"
                self.expanded=False
                self.draw()
                self.root.update_idletasks()
                self.bridge.capture_ready_at=self.bridge.now()+.55
            elif self.state!="off" and (now>=self.bridge.arm_until or self.bridge.stop_flag.is_set()):
                self.stop()
            elif self.state in ("pair","active") and not self.bridge.session and self.bridge.paired and self.bridge.remember:
                # A very short first session might finish before the QR was
                # painted away. Always clear it before returning to ready.
                self.shown_token=None
                self.shown_session=None
                self.qr_photo=None
                self.clear_clipboard()
                self.state="ready"
                self.expanded=False
                self.draw()
            elif self.state=="active" and not self.bridge.session:
                self.stop()
            if int(now)!=self.last_second:
                self.last_second=int(now)
                self.render_timer()
        self.root.after(100,self.update)

    def close(self):
        self.closed=True
        self.bridge.disarm()
        self.clear_clipboard()
        self.cleanup_server()
        self.root.destroy()


def main():
    root=tk.Tk()
    CompanionWindow(root)
    root.mainloop()


if __name__=="__main__":
    main()
