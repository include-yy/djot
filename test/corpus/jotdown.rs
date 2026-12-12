// SPDX-License-Identifier: MIT
// Render a NUL-separated batch of Djot documents without a Cargo dependency.
use std::io::{self, Read, Write};

fn main() -> io::Result<()> {
    let mut input = String::new();
    io::stdin().read_to_string(&mut input)?;
    let mut out = io::BufWriter::new(io::stdout().lock());
    for doc in input.split('\0') {
        let html = jotdown::html::render_to_string(jotdown::Parser::new(doc));
        out.write_all(html.as_bytes())?;
        out.write_all(&[0])?;
    }
    out.flush()
}
