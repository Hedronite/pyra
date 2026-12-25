//! Exact 32-byte (256-bit) big-endian `AF_UNIX` `SOCK_STREAM` doorbell frames
//! and inline RFC 6234 SHA-256 for the 96-bit rolling batch digest.

use std::io::{self, Read, Write};

pub const FRAME_SIZE: usize = 32;
pub const TRACE_ID_LEN: usize = 12;

pub const OP_PING: u8 = 0x01;
pub const OP_PONG: u8 = 0x02;
pub const OP_FENCE_EPOCH: u8 = 0x03;
pub const OP_SUBMIT_BATCH: u8 = 0x04;
pub const OP_ACK: u8 = 0x05;
pub const OP_ERR_STALE_EPOCH: u8 = 0x06;
pub const OP_ERR_INVALID: u8 = 0x07;
pub const OP_QUERY_COMMITTED: u8 = 0x08;

/// Fixed 32-byte big-endian doorbell frame.
///
/// Layout:
/// - `0`:      `op` (`u8`)
/// - `1`:      `worker_id` (`u8`; `0` = supervisor, `1..=255` = worker)
/// - `2..4`:   `flags` (`u16` BE)
/// - `4..12`:  `epoch` (`u64` BE)
/// - `12..16`: `slot_idx` (`u32` BE)
/// - `16..20`: `cursor` (`u32` BE)
/// - `20..32`: `trace_id` (`[u8; 12]`)
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DoorbellFrame {
    pub op: u8,
    pub worker_id: u8,
    pub flags: u16,
    pub epoch: u64,
    pub slot_idx: u32,
    pub cursor: u32,
    pub trace_id: [u8; TRACE_ID_LEN],
}

impl DoorbellFrame {
    pub const fn new(
        op: u8,
        worker_id: u8,
        flags: u16,
        epoch: u64,
        slot_idx: u32,
        cursor: u32,
        trace_id: [u8; TRACE_ID_LEN],
    ) -> Self {
        Self {
            op,
            worker_id,
            flags,
            epoch,
            slot_idx,
            cursor,
            trace_id,
        }
    }

    pub fn encode(&self) -> [u8; FRAME_SIZE] {
        let mut out = [0u8; FRAME_SIZE];
        out[0] = self.op;
        out[1] = self.worker_id;
        out[2..4].copy_from_slice(&self.flags.to_be_bytes());
        out[4..12].copy_from_slice(&self.epoch.to_be_bytes());
        out[12..16].copy_from_slice(&self.slot_idx.to_be_bytes());
        out[16..20].copy_from_slice(&self.cursor.to_be_bytes());
        out[20..32].copy_from_slice(&self.trace_id);
        out
    }

    pub fn decode(bytes: &[u8; FRAME_SIZE]) -> Self {
        let mut trace_id = [0u8; TRACE_ID_LEN];
        trace_id.copy_from_slice(&bytes[20..32]);
        Self {
            op: bytes[0],
            worker_id: bytes[1],
            flags: u16::from_be_bytes([bytes[2], bytes[3]]),
            epoch: u64::from_be_bytes([
                bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11],
            ]),
            slot_idx: u32::from_be_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]),
            cursor: u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]),
            trace_id,
        }
    }

    pub fn read_from<R: Read>(r: &mut R) -> io::Result<Self> {
        let mut buf = [0u8; FRAME_SIZE];
        r.read_exact(&mut buf)?;
        Ok(Self::decode(&buf))
    }

    pub fn write_to<W: Write>(&self, w: &mut W) -> io::Result<()> {
        let buf = self.encode();
        w.write_all(&buf)
    }
}

/// Exact 96-bit rolling digest update:
/// `SHA256(prev[0..12] || cursor.to_be_bytes() || trace_id[0..12])[0..12]`.
pub fn advance_rolling_digest(
    prev: &[u8; TRACE_ID_LEN],
    cursor: u32,
    trace_id: &[u8; TRACE_ID_LEN],
) -> [u8; TRACE_ID_LEN] {
    let mut input = [0u8; TRACE_ID_LEN + 4 + TRACE_ID_LEN];
    input[0..12].copy_from_slice(prev);
    input[12..16].copy_from_slice(&cursor.to_be_bytes());
    input[16..28].copy_from_slice(trace_id);
    let full = sha256(&input);
    let mut out = [0u8; TRACE_ID_LEN];
    out.copy_from_slice(&full[0..TRACE_ID_LEN]);
    out
}

/// RFC 6234 SHA-256 (zero external dependencies).
pub fn sha256(data: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];

    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity(data.len() + 72);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0x00);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    let mut w = [0u32; 64];
    for chunk in padded.chunks_exact(64) {
        for i in 0..16 {
            let j = i * 4;
            w[i] = u32::from_be_bytes([chunk[j], chunk[j + 1], chunk[j + 2], chunk[j + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = [0u8; 32];
    for (i, word) in h.iter().enumerate() {
        out[i * 4..i * 4 + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}
