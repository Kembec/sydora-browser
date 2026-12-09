//! Lower-case hex, enough for digests and signatures (no extra dependency).

pub fn encode(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push(DIGITS[(b >> 4) as usize] as char);
        out.push(DIGITS[(b & 0x0f) as usize] as char);
    }
    out
}

/// Decodes exactly `N` bytes; anything else (odd length, wrong length,
/// non-hex, upper case) is `None`, so one digest has one spelling.
pub fn decode_fixed<const N: usize>(text: &str) -> Option<[u8; N]> {
    let bytes = text.as_bytes();
    if bytes.len() != N * 2 {
        return None;
    }
    let mut out = [0u8; N];
    for (i, pair) in bytes.chunks_exact(2).enumerate() {
        out[i] = (nibble(pair[0])? << 4) | nibble(pair[1])?;
    }
    Some(out)
}

fn nibble(c: u8) -> Option<u8> {
    match c {
        b'0'..=b'9' => Some(c - b'0'),
        b'a'..=b'f' => Some(c - b'a' + 10),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip() {
        let data = [0u8, 1, 0x7f, 0x80, 0xff, 0xab];
        assert_eq!(encode(&data), "00017f80ffab");
        assert_eq!(decode_fixed::<6>("00017f80ffab"), Some(data));
    }

    #[test]
    fn rejects_bad_input() {
        assert_eq!(decode_fixed::<2>("abc"), None);
        assert_eq!(decode_fixed::<2>("abcdef"), None);
        assert_eq!(decode_fixed::<2>("ABCD"), None);
        assert_eq!(decode_fixed::<2>("zz00"), None);
    }
}
