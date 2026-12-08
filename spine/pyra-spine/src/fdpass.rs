//! File-descriptor passing over an `AF_UNIX` `SOCK_STREAM` socket.
//!
//! One byte travels with the descriptor so the peer has a message to receive;
//! the descriptor itself rides in `SCM_RIGHTS`. This is the only thing that
//! lets a second process map the exact same physical pages as the writer.

use std::io;
use std::mem;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};

/// One byte of payload, so the receiver has something to read alongside the
/// control message.
const PAYLOAD: u8 = b'F';

fn cmsg_space() -> usize {
    // SAFETY: CMSG_SPACE is a pure size computation.
    unsafe { libc::CMSG_SPACE(mem::size_of::<libc::c_int>() as u32) as usize }
}

/// A connected `AF_UNIX` `SOCK_STREAM` pair, for a writer and a reader in the
/// same process or across a forked child.
pub fn socketpair() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0 as libc::c_int; 2];
    // SAFETY: `fds` is a two-element array, which is what socketpair writes.
    let rc = unsafe { libc::socketpair(libc::AF_UNIX, libc::SOCK_STREAM, 0, fds.as_mut_ptr()) };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: both descriptors are fresh and owned.
    unsafe { Ok((OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1]))) }
}

/// Send `fd` over `sock`. The descriptor stays open in the sender.
pub fn send_fd(sock: RawFd, fd: RawFd) -> io::Result<()> {
    let mut iov_buf = [PAYLOAD];
    let mut iov = libc::iovec {
        iov_base: iov_buf.as_mut_ptr().cast(),
        iov_len: iov_buf.len(),
    };
    // `u64` words keep the control buffer aligned for `cmsghdr`.
    let mut control = [0u64; 8];
    // SAFETY: `control` is larger than cmsg_space() and aligned for cmsghdr.
    let mut msg: libc::msghdr = unsafe { mem::zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.as_mut_ptr().cast();
    msg.msg_controllen = cmsg_space() as _;

    // SAFETY: the buffers above outlive every pointer stored in `msg`.
    unsafe {
        let cmsg = libc::CMSG_FIRSTHDR(&msg);
        if cmsg.is_null() {
            return Err(io::Error::new(io::ErrorKind::Other, "no control buffer"));
        }
        (*cmsg).cmsg_level = libc::SOL_SOCKET;
        (*cmsg).cmsg_type = libc::SCM_RIGHTS;
        (*cmsg).cmsg_len = libc::CMSG_LEN(mem::size_of::<libc::c_int>() as u32) as _;
        let data = libc::CMSG_DATA(cmsg);
        std::ptr::copy_nonoverlapping((&fd as *const RawFd).cast::<u8>(), data, mem::size_of::<RawFd>());
        msg.msg_controllen = (*cmsg).cmsg_len as _;
    }

    // SAFETY: `msg` describes valid buffers.
    let sent = unsafe { libc::sendmsg(sock, &msg, 0) };
    if sent < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Receive a descriptor sent by [`send_fd`]. The caller owns the result.
pub fn recv_fd(sock: RawFd) -> io::Result<OwnedFd> {
    let mut iov_buf = [0u8; 1];
    let mut iov = libc::iovec {
        iov_base: iov_buf.as_mut_ptr().cast(),
        iov_len: iov_buf.len(),
    };
    let mut control = [0u64; 8];
    // SAFETY: `control` is larger than cmsg_space() and aligned for cmsghdr.
    let mut msg: libc::msghdr = unsafe { mem::zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.as_mut_ptr().cast();
    msg.msg_controllen = cmsg_space() as _;

    // SAFETY: `msg` describes valid buffers.
    let got = unsafe { libc::recvmsg(sock, &mut msg, 0) };
    if got < 0 {
        return Err(io::Error::last_os_error());
    }
    if got == 0 {
        return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "peer closed"));
    }

    // SAFETY: `msg` was filled in by recvmsg.
    unsafe {
        let cmsg = libc::CMSG_FIRSTHDR(&msg);
        if cmsg.is_null()
            || (*cmsg).cmsg_level != libc::SOL_SOCKET
            || (*cmsg).cmsg_type != libc::SCM_RIGHTS
        {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "no SCM_RIGHTS"));
        }
        let mut fd: RawFd = -1;
        std::ptr::copy_nonoverlapping(libc::CMSG_DATA(cmsg), (&mut fd as *mut RawFd).cast::<u8>(), mem::size_of::<RawFd>());
        if fd < 0 {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "bad descriptor"));
        }
        Ok(OwnedFd::from_raw_fd(fd))
    }
}

/// Convenience for the common in-process case.
pub fn send_arena_fd(sock: &OwnedFd, arena_fd: RawFd) -> io::Result<()> {
    send_fd(sock.as_raw_fd(), arena_fd)
}

/// Convenience for the common in-process case.
pub fn recv_arena_fd(sock: &OwnedFd) -> io::Result<OwnedFd> {
    recv_fd(sock.as_raw_fd())
}
