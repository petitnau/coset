//! Extract selected byte ranges of one continuous 2 MiB-window LZX folder.
//! The caller verifies the official Swift installer before passing any data,
//! then verifies each embedded payload against its WiX SHA-512 manifest.
use std::{
    env,
    fs::File,
    io::{BufReader, Read, Seek, SeekFrom, Write},
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = env::args().skip(1).collect();
    if args.len() < 6 || args.len() % 3 != 0 {
        return Err("expected cabinet offset block-count [start size destination]...".into());
    }
    let mut input = BufReader::new(File::open(&args[0])?);
    input.seek(SeekFrom::Start(args[1].parse()?))?;
    let count: usize = args[2].parse()?;
    let mut outputs = Vec::new();
    for spec in args[3..].chunks_exact(3) {
        let start = spec[0].parse::<usize>()?;
        let size = spec[1].parse::<usize>()?;
        let end = start.checked_add(size).ok_or("invalid file length")?;
        outputs.push((start, end, File::create_new(&spec[2])?));
    }
    let stop = outputs.iter().map(|(_, end, _)| *end).max().unwrap_or(0);
    let mut decoder = lzxd::Lzxd::new(lzxd::WindowSize::MB2);
    let mut offset = 0;
    for _ in 0..count {
        // Each CFDATA block starts with a checksum and two little-endian lengths.
        let mut header = [0u8; 8];
        input.read_exact(&mut header)?;
        let compressed = u16::from_le_bytes([header[4], header[5]]) as usize;
        let size = u16::from_le_bytes([header[6], header[7]]) as usize;
        let mut block = vec![0u8; compressed];
        input.read_exact(&mut block)?;
        let data = decoder.decompress_next(&block, size)?;
        let end = offset + data.len();
        for (start, finish, file) in &mut outputs {
            let from = offset.max(*start);
            let to = end.min(*finish);
            if from < to {
                file.write_all(&data[from - offset..to - offset])?;
            }
        }
        offset = end;
        if offset >= stop {
            return Ok(());
        }
    }
    Err("cabinet ended before the requested file".into())
}
