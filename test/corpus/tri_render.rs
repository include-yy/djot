// SPDX-License-Identifier: MIT
// Lengths in UTF-8 bytes preserve CR, NUL and empty documents.
use std::io::{self, BufRead, Read, Write};

fn main() -> io::Result<()> {
    let mut input = io::stdin().lock();
    let mut output = io::BufWriter::new(io::stdout().lock());
    let mut header = String::new();
    let mut bytes = Vec::new();
    loop {
        header.clear();
        if input.read_line(&mut header)? == 0 {
            return output.flush();
        }
        bytes.resize(header.trim_end().parse().expect("byte count"), 0);
        input.read_exact(&mut bytes)?;
        let doc = std::str::from_utf8(&bytes).expect("UTF-8 input");
        let result =
            std::panic::catch_unwind(|| jotdown::html::render_to_string(jotdown::Parser::new(doc)));
        let (status, text) = match result {
            Ok(html) => ("OK", html),
            Err(_) => ("ERR", String::from("jotdown panic")),
        };
        writeln!(output, "{} {}", status, text.len())?;
        output.write_all(text.as_bytes())?;
    }
}
