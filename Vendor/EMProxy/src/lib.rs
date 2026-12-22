// Jackson Coxson, SideStore/em_proxy 6e117e140ca7cff4ff106bdefa18147552a0e592
// Modified 2026-12-19: local keys, fixed endpoint, narrow packet filter, renamed ABI.

use std::{
    ffi::CStr,
    net::SocketAddrV4,
    os::raw::{c_char, c_int},
    sync::{
        mpsc::{channel, Sender},
        atomic::{AtomicBool, Ordering},
        Mutex,
    },
};
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use base64::Engine;
use boringtun::x25519::{PublicKey, StaticSecret};
use log::error;
use once_cell::sync::Lazy;

pub type LogCallbackFn = unsafe extern "C" fn(level: c_int, msg: *const c_char) -> bool;

pub struct ProxyHandle {
    pub sender: Sender<()>,
    pub join_handle: Option<std::thread::JoinHandle<()>>,
}

static GLOBAL_HANDLE: Lazy<Mutex<Option<ProxyHandle>>> = Lazy::new(|| Mutex::new(None));
static LOG_CALLBACK: Lazy<Mutex<Option<LogCallbackFn>>> = Lazy::new(|| Mutex::new(None));
// Only a successfully decrypted, allowed local IPv4 packet counts. No
// packet contents, addresses, keys or logs leave the relay.
static AUTHENTICATED_TRAFFIC: AtomicBool = AtomicBool::new(false);

#[no_mangle]
pub extern "C" fn sky_emp_authenticated_traffic() -> bool {
    AUTHENTICATED_TRAFFIC.load(Ordering::Relaxed)
}

#[no_mangle]
pub unsafe extern "C" fn sky_emp_log_callback(cb: Option<LogCallbackFn>) {
    let mut lock = LOG_CALLBACK.lock().unwrap_or_else(|e| e.into_inner());
    *lock = cb;
}

fn log_msg(level: c_int, msg: String) {
    let cb = {
        let lock = LOG_CALLBACK.lock().unwrap_or_else(|e| e.into_inner());
        *lock
    };

    if let Some(cb) = cb {
        if let Ok(c_msg) = std::ffi::CString::new(msg.clone()) {
            unsafe {
                if cb(level, c_msg.as_ptr()) {
                    return;
                }
            }
        }
    }

    match level {
        0 => println!("[DEBUG] {}", msg),
        1 => println!("[INFO] {}", msg),
        2 => println!("[WARN] {}", msg),
        _ => error!("{}", msg),
    }
}

fn start_loopback(bind_addr: SocketAddrV4, server_private: &str, client_public: &str) -> Result<ProxyHandle, c_int> {
    let (tx, rx) = channel();
    let server_private_bytes = match BASE64_STANDARD.decode(&server_private) {
        Ok(b) => match <[u8; 32]>::try_from(b.as_slice()) {
            Ok(arr) => arr,
            Err(_) => {
                log_msg(3, "Failed to parse server private key: invalid length".to_string());
                return Err(-5);
            }
        },
        Err(e) => {
            log_msg(3, format!("Failed to parse server private key: {:?}", e));
            return Err(-5);
        }
    };
    let server_private = StaticSecret::from(server_private_bytes);

    let client_public_bytes = match BASE64_STANDARD.decode(&client_public) {
        Ok(b) => match <[u8; 32]>::try_from(b.as_slice()) {
            Ok(arr) => arr,
            Err(_) => {
                log_msg(3, "Failed to parse client public key: invalid length".to_string());
                return Err(-5);
            }
        },
        Err(e) => {
            log_msg(3, format!("Failed to parse client public key: {:?}", e));
            return Err(-5);
        }
    };
    let client_public = PublicKey::from(client_public_bytes);

    let mut tun = boringtun::noise::Tunn::new(
        server_private,
        client_public,
        None,
        None,
        0,
        None,
    );

    // Synchronously bind socket before returning to caller
    let socket = match std::net::UdpSocket::bind(bind_addr) {
        Ok(s) => s,
        Err(e) => {
            log_msg(3, format!("EMP socket bind error: {:?}", e));
            return Err(-4);
        }
    };

    let join_handle = std::thread::spawn(move || {
        let mut ready = false;
        loop {
            // Attempt to read from the UDP socket
            match socket.set_read_timeout(Some(std::time::Duration::from_millis(50))) {
                Ok(_) => {}
                Err(e) => {
                    log_msg(2, format!("Unable to set UDP timeout: {:?}\nRebinding to socket", e));
                    continue;
                }
            }
            let mut buf = [0_u8; 2048]; // we can use a small buffer because it will tell us if more is needed
            match socket.recv_from(&mut buf) {
                Ok((size, endpoint)) => {
                    // Parse it with boringtun
                    let mut unencrypted_buf = [0; 2176];
                    let p =
                        tun.decapsulate(Some(endpoint.ip()), &buf[..size], &mut unencrypted_buf);

                    match p {
                        boringtun::noise::TunnResult::Done => {
                            // literally nobody knows what to do with this
                            if !ready {
                                ready = true;
                                log_msg(1, "Ready!!".to_string());
                            }
                        }
                        boringtun::noise::TunnResult::Err(e) => {
                            log_msg(2, format!("Decapsulation error: {:?}", e));
                        }
                        boringtun::noise::TunnResult::WriteToNetwork(b) => {
                            if let Err(e) = socket.send_to(b, endpoint) {
                                log_msg(3, format!("Error sending UDP packet: {:?}", e));
                            }
                            loop {
                                let p =
                                    tun.decapsulate(Some(endpoint.ip()), &[], &mut unencrypted_buf);
                                match p {
                                    boringtun::noise::TunnResult::WriteToNetwork(b) => {
                                        if let Err(e) = socket.send_to(b, endpoint) {
                                            log_msg(3, format!("Error sending UDP packet: {:?}", e));
                                        }
                                    }
                                    _ => break,
                                }
                            }
                        }
                        boringtun::noise::TunnResult::WriteToTunnelV4(b, _addr) => {
                            if b.len() < 20 || b[12..16] != [10,7,0,10] || b[16..20] != [10,7,0,1] || !matches!(b[9], 6 | 17) { continue; }
                            AUTHENTICATED_TRAFFIC.store(true, Ordering::Relaxed);
                            // Swap bytes 12-15 with 16-19
                            b.swap(12, 16);
                            b.swap(13, 17);
                            b.swap(14, 18);
                            b.swap(15, 19);

                            let mut buf = [0_u8; 2048];
                            match tun.encapsulate(b, &mut buf) {
                                boringtun::noise::TunnResult::WriteToNetwork(b) => {
                                    if let Err(e) = socket.send_to(b, endpoint) {
                                        log_msg(3, format!("Error sending UDP packet: {:?}", e));
                                    }
                                }
                                _ => {
                                    log_msg(2, "Unexpected result".to_string());
                                }
                            }
                        }
                        boringtun::noise::TunnResult::WriteToTunnelV6(_b, _addr) => {
                            log_msg(2, "IPv6 packet ignored".to_string());
                        }
                    }
                }
                Err(e) => match e.kind() {
                    std::io::ErrorKind::WouldBlock => {}
                    std::io::ErrorKind::TimedOut => {}
                    _ => {
                        log_msg(3, format!("Error receiving: {}", e));
                        std::thread::sleep(std::time::Duration::from_millis(10));
                        continue;
                    }
                },
            }
            // Die if instructed or if the handle was destroyed
            match rx.try_recv() {
                Ok(_) => {
                    log_msg(1, "EMP instructed to die".to_string());
                    return;
                }
                Err(e) => match e {
                    std::sync::mpsc::TryRecvError::Empty => continue,
                    std::sync::mpsc::TryRecvError::Disconnected => {
                        log_msg(1, "Handle has been destroyed".to_string());
                        return;
                    }
                },
            }
        }
    });

    Ok(ProxyHandle {
        sender: tx,
        join_handle: Some(join_handle),
    })
}

#[no_mangle]
/// Safety: callers must supply two NUL-terminated base64 strings.
pub unsafe extern "C" fn sky_emp_start(server: *const c_char, client: *const c_char) -> c_int {
    let mut handle_lock = GLOBAL_HANDLE.lock().unwrap_or_else(|e| e.into_inner());
    if handle_lock.is_some() { return 0; }
    if server.is_null() || client.is_null() { return -1; }
    let (Ok(secret), Ok(peer)) = (CStr::from_ptr(server).to_str(), CStr::from_ptr(client).to_str()) else { return -2; };
    let address = SocketAddrV4::new(std::net::Ipv4Addr::LOCALHOST, 51820);
    AUTHENTICATED_TRAFFIC.store(false, Ordering::Relaxed);
    let handle = match start_loopback(address, secret, peer) {
        Ok(h) => h,
        Err(err) => return err,
    };

    *handle_lock = Some(handle);

    0
}

#[no_mangle]
/// Stops further emotional damage
/// # Returns
/// 0 on success, -1 if no server running, -2 if failed to send stop signal, -3 if thread join failed
/// # Safety
/// Don't be stupid
pub unsafe extern "C" fn sky_emp_stop() -> c_int {
    let mut handle_lock = GLOBAL_HANDLE.lock().unwrap_or_else(|e| e.into_inner());
    match handle_lock.take() {
        Some(handle) => {
            let send_res = handle.sender.send(());
            let join_res = if let Some(jh) = handle.join_handle {
                jh.join()
            } else {
                Ok(())
            };
            AUTHENTICATED_TRAFFIC.store(false, Ordering::Relaxed);
            match (send_res, join_res) {
                (Ok(()), Ok(())) => 0,
                (Err(_), _) => -2,
                (_, Err(_)) => -3,
            }
        }
        None => -1,
    }
}
