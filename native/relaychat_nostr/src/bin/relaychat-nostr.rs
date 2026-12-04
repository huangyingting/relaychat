use std::io::{self, BufRead, ErrorKind, Read, Write};
use zeroize::Zeroize;

const MAX_STDIO_JSON_BYTES: u64 = 20 * 1024 * 1024;

fn write_line_handling_broken_pipe(
    stdout: &mut io::StdoutLock<'_>,
    line: &str,
) -> io::Result<bool> {
    match writeln!(stdout, "{line}").and_then(|()| stdout.flush()) {
        Ok(()) => Ok(true),
        Err(err) if err.kind() == ErrorKind::BrokenPipe => Ok(false),
        Err(err) => Err(err),
    }
}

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
            input.zeroize();
            break;
        }
        let oversized_unterminated =
            input.last() != Some(&b'\n') && length as u64 >= MAX_STDIO_JSON_BYTES + 2;
        if oversized_unterminated {
            input.zeroize();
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
            if !write_line_handling_broken_pipe(
                &mut stdout,
                "{\"ok\":false,\"error\":\"payload_too_large\"}",
            )? {
                break;
            }
        } else {
            if input.last() == Some(&b'\n') {
                input.pop();
            }
            if input.last() == Some(&b'\r') {
                input.pop();
            }
            let mut response = if input.len() as u64 > MAX_STDIO_JSON_BYTES {
                "{\"ok\":false,\"error\":\"payload_too_large\"}".to_owned()
            } else {
                relaychat_nostr::ffi::request_json(&input)
            };
            input.zeroize();
            let write_result = write_line_handling_broken_pipe(&mut stdout, &response);
            response.zeroize();
            if !write_result? {
                break;
            }
        }
    }
    Ok(())
}
