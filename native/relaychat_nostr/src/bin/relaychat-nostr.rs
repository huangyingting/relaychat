use std::io::{self, BufRead, Read, Write};

const MAX_STDIO_JSON_BYTES: u64 = 2 * 1024 * 1024;

fn main() -> io::Result<()> {
    let stdin = io::stdin();
    let mut reader = stdin.lock();
    let mut stdout = io::stdout().lock();
    loop {
        let mut input = Vec::new();
        let length = reader
            .by_ref()
            .take(MAX_STDIO_JSON_BYTES + 2)
            .read_until(b'\n', &mut input)?;
        if length == 0 {
            break;
        }
        if input.last() != Some(&b'\n') && length as u64 >= MAX_STDIO_JSON_BYTES + 2 {
            loop {
                let available = reader.fill_buf()?;
                if available.is_empty() {
                    break;
                }
                let newline = available.iter().position(|value| *value == b'\n');
                let consumed = newline.map_or(available.len(), |offset| offset + 1);
                reader.consume(consumed);
                if newline.is_some() {
                    break;
                }
            }
            writeln!(stdout, "{{\"ok\":false,\"error\":\"payload_too_large\"}}")?;
        } else {
            if input.last() == Some(&b'\n') {
                input.pop();
            }
            if input.last() == Some(&b'\r') {
                input.pop();
            }
            writeln!(stdout, "{}", relaychat_nostr::ffi::request_json(&input))?;
        }
        stdout.flush()?;
    }
    Ok(())
}
