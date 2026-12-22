"""Run as the signed-in Windows user, not administrator or service."""
import ctypes
import os
import io
import socket
import tempfile
import threading
from pathlib import Path
import tkinter as tk
from tkinter import messagebox
import pyautogui as mouse
from PIL import ImageGrab, ImageTk, ImageDraw
import qrcode
from bridge import Bridge, LocalServer, handler_for, make_certificate, pairing_string, local_ipv4, PORT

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
        if pid.value == os.getpid(): return kind == "click"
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
    try:
        with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1",9)) # Routing lookup, no data is sent.
            addresses.add(s.getsockname()[0])
    except OSError: pass
    try: addresses.update(socket.gethostbyname_ex(socket.gethostname())[2])
    except OSError: pass
    return sorted(a for a in addresses if local_ipv4(a))

def main():
    root=tk.Tk();root.title("Skydive PC Companion");root.attributes("-topmost",True)
    root.geometry("440x650");root.resizable(False,False)
    bridge=Bridge(Desktop()); server=None; temp=None; fingerprint=""; selected=tk.StringVar()
    addresses=discover()
    if addresses: selected.set(addresses[0])
    tk.Label(root,text="Skydive PC Companion",font=("Segoe UI",17,"bold")).pack(pady=(14,8))
    tk.Label(root,text="Local Wi-Fi only • Your screen can be shared with OpenAI.\nKeep this window open. Stop at any time.",wraplength=370,justify="center").pack(pady=5)
    tk.Label(root,text="PC network address").pack()
    tk.OptionMenu(root,selected,*(addresses or ["No private IPv4 available"])).pack()
    status=tk.StringVar(value="OFF — No remote access")
    tk.Label(root,textvariable=status,fg="#185ea2",wraplength=365,font=("Segoe UI",11,"bold")).pack(pady=8)
    qr_label=tk.Label(root);qr_label.pack(pady=4)
    shown_token=None
    def stop():
        nonlocal shown_token
        bridge.disarm()
        qr_label.config(image="");qr_label.image=None
        shown_token=None
        try:
            if root.clipboard_get().startswith("skydivepc:"): root.clipboard_clear()
        except tk.TclError: pass
        status.set("OFF — No remote access")
    def arm():
        nonlocal server,temp,fingerprint,shown_token
        if not messagebox.askokcancel("Enable local PC control","Allow your paired iPhone to view and control this desktop for up to 30 minutes? Screen and microphone can be shared with OpenAI when you start a voice session. Do not open sensitive screens."):
            return
        try:
            stop()
            if server: server.shutdown();server.server_close();server=None
            if temp: temp.cleanup()
            address=selected.get()
            if not local_ipv4(address): raise ValueError("Select a private IPv4 Wi-Fi address.")
            temp=tempfile.TemporaryDirectory()
            ctx,fingerprint=make_certificate(address,Path(temp.name))
            server=LocalServer((address,PORT),handler_for(bridge))
            server.tls_context=ctx
            threading.Thread(target=server.serve_forever,daemon=True).start()
            bridge.arm()
            img=qrcode.make(pairing_string(address,fingerprint,bridge.token),box_size=5,border=4).convert("RGB")
            photo=ImageTk.PhotoImage(img)
            qr_label.config(image=photo);qr_label.image=photo
            shown_token=bridge.token
            status.set("ARMED — Scan this QR in Skydive on your iPhone.")
        except Exception:
            stop()
            messagebox.showerror("Could not start","Check your private network address, firewall, and whether another companion is running.")
    def copy_code():
        if shown_token and bridge.now() < bridge.arm_until:
            root.clipboard_clear()
            root.clipboard_append(pairing_string(selected.get(),fingerprint,shown_token))
            status.set("Pairing code copied locally. Prefer scanning the QR.")
    tk.Button(root,text="Copy pairing code",command=copy_code).pack(pady=2)
    tk.Button(root,text="Arm local control (30 minutes)",command=arm,width=34).pack(pady=6)
    tk.Button(root,text="STOP PC CONTROL",command=stop,bg="#b42318",fg="white",font=("Segoe UI",11,"bold"),width=30).pack(pady=6)
    def update():
        nonlocal shown_token
        with bridge.lock:
            bridge.tick()
            if bridge.paired and shown_token:
                qr_label.config(image="");qr_label.image=None;shown_token=None
                try:
                    if root.clipboard_get().startswith("skydivepc:"): root.clipboard_clear()
                except tk.TclError: pass
                root.update_idletasks()
                bridge.capture_ready_at=bridge.now()+.45
            if bridge.now()>=bridge.arm_until or bridge.stop_flag.is_set():
                if shown_token: qr_label.config(image="");qr_label.image=None;shown_token=None
                status.set("OFF — No remote access")
            elif bridge.session:
                status.set("ACTIVE — Screen and controls shared. Press STOP to revoke.")
            elif bridge.paired:
                status.set("ARMED — Paired phone may start a session.")
            # Prevent remote pointer clicks/drags in this local control panel.
            bridge.protected_area=(max(0,root.winfo_rootx()-12),max(0,root.winfo_rooty()-45),root.winfo_rootx()+root.winfo_width()+12,root.winfo_rooty()+root.winfo_height()+12)
        root.after(100,update)
    def close():
        stop()
        if server: server.shutdown();server.server_close()
        if temp: temp.cleanup()
        root.destroy()
    root.protocol("WM_DELETE_WINDOW",close);update();root.mainloop()

if __name__=="__main__":main()
