//! Pure-Rust ISO/IEC 18004 QR Code Byte-Mode (ECC Level L, Versions 1–18)
//! encoder with Unicode half-block terminal renderer (`render_terminal`).

struct VersionSpec {
    version: usize,
    ec_per_block: usize,
    block_data_sizes: &'static [usize],
    align_centers: &'static [usize],
}

impl VersionSpec {
    fn total_data_codewords(&self) -> usize {
        self.block_data_sizes.iter().sum()
    }
}

const LEVEL_L_SPECS: &[VersionSpec] = &[
    VersionSpec {
        version: 1,
        ec_per_block: 7,
        block_data_sizes: &[19],
        align_centers: &[],
    },
    VersionSpec {
        version: 2,
        ec_per_block: 10,
        block_data_sizes: &[34],
        align_centers: &[6, 18],
    },
    VersionSpec {
        version: 3,
        ec_per_block: 15,
        block_data_sizes: &[55],
        align_centers: &[6, 22],
    },
    VersionSpec {
        version: 4,
        ec_per_block: 20,
        block_data_sizes: &[80],
        align_centers: &[6, 26],
    },
    VersionSpec {
        version: 5,
        ec_per_block: 26,
        block_data_sizes: &[108],
        align_centers: &[6, 30],
    },
    VersionSpec {
        version: 6,
        ec_per_block: 18,
        block_data_sizes: &[68, 68],
        align_centers: &[6, 34],
    },
    VersionSpec {
        version: 7,
        ec_per_block: 20,
        block_data_sizes: &[78, 78],
        align_centers: &[6, 22, 38],
    },
    VersionSpec {
        version: 8,
        ec_per_block: 24,
        block_data_sizes: &[97, 97],
        align_centers: &[6, 24, 42],
    },
    VersionSpec {
        version: 9,
        ec_per_block: 30,
        block_data_sizes: &[116, 116],
        align_centers: &[6, 26, 46],
    },
    VersionSpec {
        version: 10,
        ec_per_block: 18,
        block_data_sizes: &[68, 68, 69, 69],
        align_centers: &[6, 28, 50],
    },
    VersionSpec {
        version: 11,
        ec_per_block: 20,
        block_data_sizes: &[81, 81, 81, 81],
        align_centers: &[6, 30, 54],
    },
    VersionSpec {
        version: 12,
        ec_per_block: 24,
        block_data_sizes: &[92, 92, 93, 93],
        align_centers: &[6, 32, 58],
    },
    VersionSpec {
        version: 13,
        ec_per_block: 26,
        block_data_sizes: &[107, 107, 107, 107],
        align_centers: &[6, 34, 62],
    },
    VersionSpec {
        version: 14,
        ec_per_block: 30,
        block_data_sizes: &[115, 115, 115, 116],
        align_centers: &[6, 26, 46, 66],
    },
    VersionSpec {
        version: 15,
        ec_per_block: 22,
        block_data_sizes: &[87, 87, 87, 87, 87, 88],
        align_centers: &[6, 26, 48, 70],
    },
    VersionSpec {
        version: 16,
        ec_per_block: 24,
        block_data_sizes: &[98, 98, 98, 98, 98, 99],
        align_centers: &[6, 26, 50, 74],
    },
    VersionSpec {
        version: 17,
        ec_per_block: 28,
        block_data_sizes: &[107, 108, 108, 108, 108, 108],
        align_centers: &[6, 30, 54, 78],
    },
    VersionSpec {
        version: 18,
        ec_per_block: 30,
        block_data_sizes: &[120, 120, 120, 120, 120, 121],
        align_centers: &[6, 30, 56, 82],
    },
];

pub fn encode_matrix(text: &str) -> Result<Vec<Vec<bool>>, &'static str> {
    let data = text.as_bytes();
    let spec = LEVEL_L_SPECS
        .iter()
        .find(|s| {
            let count_bits = if s.version <= 9 { 8 } else { 16 };
            4 + count_bits + data.len() * 8 <= s.total_data_codewords() * 8
        })
        .ok_or("QR payload exceeds Version 18-L capacity (718 bytes)")?;

    let cw = interleave_rs(&encode_data_cw(data, spec), spec);
    let size = 17 + spec.version * 4;
    let mut base = vec![vec![0u8; size]; size];
    let mut is_func = vec![vec![0u8; size]; size];
    draw_function_patterns(&mut base, &mut is_func, spec, size);
    place_data_bits(&mut base, &is_func, &cw, size);

    let mut best_pen = usize::MAX;
    let mut best_grid = base.clone();
    for mask in 0..8u8 {
        let mut cand = base.clone();
        apply_mask(&mut cand, &is_func, mask, size);
        draw_format_bits(&mut cand, mask, size);
        let pen = compute_penalty(&cand, size);
        if pen < best_pen {
            best_pen = pen;
            best_grid = cand;
        }
    }
    Ok(best_grid
        .into_iter()
        .map(|row| row.into_iter().map(|b| b != 0).collect())
        .collect())
}

pub fn render_terminal(text: &str) -> Result<String, &'static str> {
    let mods = encode_matrix(text)?;
    let size = mods.len();
    const QUIET: usize = 4;
    let total = size + QUIET * 2;
    let is_dark = |r: usize, c: usize| -> bool {
        if r < QUIET || c < QUIET || r >= size + QUIET || c >= size + QUIET {
            false
        } else {
            mods[r - QUIET][c - QUIET]
        }
    };
    let mut out = String::with_capacity(total * (total / 2 + 2) * 3);
    let mut r = 0usize;
    while r < total {
        for c in 0..total {
            let top = is_dark(r, c);
            let bot = if r + 1 < total {
                is_dark(r + 1, c)
            } else {
                false
            };
            out.push(match (top, bot) {
                (false, false) => '█',
                (false, true) => '▀',
                (true, false) => '▄',
                (true, true) => ' ',
            });
        }
        out.push('\n');
        r += 2;
    }
    Ok(out)
}

fn encode_data_cw(data: &[u8], spec: &VersionSpec) -> Vec<u8> {
    let cap_bits = spec.total_data_codewords() * 8;
    let mut bits = Vec::with_capacity(cap_bits);
    let push_bits = |dst: &mut Vec<u8>, val: usize, count: usize| {
        for i in (0..count).rev() {
            dst.push(((val >> i) & 1) as u8);
        }
    };
    push_bits(&mut bits, 0x4, 4);
    push_bits(
        &mut bits,
        data.len(),
        if spec.version <= 9 { 8 } else { 16 },
    );
    for &b in data {
        push_bits(&mut bits, usize::from(b), 8);
    }
    let term = (cap_bits - bits.len()).min(4);
    push_bits(&mut bits, 0, term);
    while !bits.len().is_multiple_of(8) {
        bits.push(0);
    }
    let mut out = vec![0u8; spec.total_data_codewords()];
    let filled = bits.len() / 8;
    for i in 0..filled {
        let mut v = 0u8;
        for b in 0..8 {
            v = (v << 1) | bits[i * 8 + b];
        }
        out[i] = v;
    }
    let pad = [0xECu8, 0x11u8];
    for (idx, slot) in out.iter_mut().skip(filled).enumerate() {
        *slot = pad[idx & 1];
    }
    out
}

fn gf_mul(x: u8, y: u8) -> u8 {
    let mut z = 0u16;
    for i in (0..8).rev() {
        z = (z << 1) ^ ((z >> 7) * 0x11D);
        z ^= u16::from((y >> i) & 1) * u16::from(x);
    }
    z as u8
}

fn rs_divisor(deg: usize) -> Vec<u8> {
    let mut res = vec![0u8; deg];
    res[deg - 1] = 1;
    let mut root = 1u8;
    for _ in 0..deg {
        for j in 0..deg {
            res[j] = gf_mul(res[j], root);
            if j + 1 < deg {
                res[j] ^= res[j + 1];
            }
        }
        root = gf_mul(root, 0x02);
    }
    res
}

fn rs_remainder(data: &[u8], div: &[u8]) -> Vec<u8> {
    let mut rem = vec![0u8; div.len()];
    for &b in data {
        let f = b ^ rem[0];
        for i in 0..rem.len() - 1 {
            rem[i] = rem[i + 1] ^ gf_mul(div[i], f);
        }
        let last = rem.len() - 1;
        rem[last] = gf_mul(div[last], f);
    }
    rem
}

fn interleave_rs(data: &[u8], spec: &VersionSpec) -> Vec<u8> {
    let div = rs_divisor(spec.ec_per_block);
    let mut blocks = Vec::with_capacity(spec.block_data_sizes.len());
    let mut ecs = Vec::with_capacity(spec.block_data_sizes.len());
    let mut off = 0usize;
    let mut max_len = 0usize;
    for &len in spec.block_data_sizes {
        let sl = &data[off..off + len];
        off += len;
        blocks.push(sl);
        ecs.push(rs_remainder(sl, &div));
        max_len = max_len.max(len);
    }
    let mut out = Vec::with_capacity(data.len() + ecs.len() * spec.ec_per_block);
    for i in 0..max_len {
        for blk in &blocks {
            if i < blk.len() {
                out.push(blk[i]);
            }
        }
    }
    for i in 0..spec.ec_per_block {
        for ec in &ecs {
            out.push(ec[i]);
        }
    }
    out
}

fn set_func(g: &mut [Vec<u8>], f: &mut [Vec<u8>], r: usize, c: usize, dark: bool) {
    g[r][c] = u8::from(dark);
    f[r][c] = 1;
}

fn draw_finder(g: &mut [Vec<u8>], f: &mut [Vec<u8>], cr: isize, cc: isize, size: usize) {
    for dr in -4..=4isize {
        for dc in -4..=4isize {
            let r = cr + dr;
            let c = cc + dc;
            if r < 0 || c < 0 || r >= size as isize || c >= size as isize {
                continue;
            }
            let d = dr.abs().max(dc.abs());
            set_func(g, f, r as usize, c as usize, d != 2 && d != 4);
        }
    }
}

fn draw_align(g: &mut [Vec<u8>], f: &mut [Vec<u8>], cr: usize, cc: usize) {
    for dr in -2..=2isize {
        for dc in -2..=2isize {
            let d = dr.abs().max(dc.abs());
            set_func(
                g,
                f,
                (cr as isize + dr) as usize,
                (cc as isize + dc) as usize,
                d != 1,
            );
        }
    }
}

fn draw_function_patterns(g: &mut [Vec<u8>], f: &mut [Vec<u8>], spec: &VersionSpec, size: usize) {
    for i in 0..size {
        set_func(g, f, 6, i, i % 2 == 0);
        set_func(g, f, i, 6, i % 2 == 0);
    }
    let s = size as isize;
    draw_finder(g, f, 3, 3, size);
    draw_finder(g, f, 3, s - 4, size);
    draw_finder(g, f, s - 4, 3, size);
    let ac = spec.align_centers;
    for (i, &r) in ac.iter().enumerate() {
        for (j, &c) in ac.iter().enumerate() {
            if (i == 0 && j == 0) || (i == 0 && j + 1 == ac.len()) || (i + 1 == ac.len() && j == 0)
            {
                continue;
            }
            draw_align(g, f, r, c);
        }
    }
    for i in 0..=8 {
        if i != 6 {
            f[8][i] = 1;
            f[i][8] = 1;
        }
    }
    for i in 0..8 {
        f[8][size - 1 - i] = 1;
        f[size - 1 - i][8] = 1;
    }
    set_func(g, f, size - 8, 8, true);
    if spec.version >= 7 {
        let mut rem = spec.version;
        for _ in 0..12 {
            rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
        }
        let bits = (spec.version << 12) | rem;
        for i in 0..18 {
            let dark = ((bits >> i) & 1) != 0;
            let a = size - 11 + (i % 3);
            let b = i / 3;
            set_func(g, f, a, b, dark);
            set_func(g, f, b, a, dark);
        }
    }
}

fn place_data_bits(g: &mut [Vec<u8>], f: &[Vec<u8>], cw: &[u8], size: usize) {
    let mut bit_idx = 0usize;
    let total = cw.len() * 8;
    let mut right = (size - 1) as isize;
    while right >= 1 {
        if right == 6 {
            right = 5;
        }
        for vert in 0..size {
            for j in 0..2isize {
                let col = (right - j) as usize;
                let upward = ((right + 1) & 2) == 0;
                let row = if upward { size - 1 - vert } else { vert };
                if f[row][col] == 0 && bit_idx < total {
                    g[row][col] = (cw[bit_idx >> 3] >> (7 - (bit_idx & 7))) & 1;
                    bit_idx += 1;
                }
            }
        }
        right -= 2;
    }
}

fn apply_mask(g: &mut [Vec<u8>], f: &[Vec<u8>], mask: u8, size: usize) {
    for r in 0..size {
        for c in 0..size {
            if f[r][c] != 0 {
                continue;
            }
            let inv = match mask {
                0 => (r + c) % 2 == 0,
                1 => r % 2 == 0,
                2 => c % 3 == 0,
                3 => (r + c) % 3 == 0,
                4 => (r / 2 + c / 3) % 2 == 0,
                5 => (r * c) % 2 + (r * c) % 3 == 0,
                6 => ((r * c) % 2 + (r * c) % 3) % 2 == 0,
                _ => ((r + c) % 2 + (r * c) % 3) % 2 == 0,
            };
            if inv {
                g[r][c] ^= 1;
            }
        }
    }
}

fn draw_format_bits(g: &mut [Vec<u8>], mask: u8, size: usize) {
    let data = (0x01u16 << 3) | u16::from(mask);
    let mut rem = data;
    for _ in 0..10 {
        rem = (rem << 1) ^ ((rem >> 9) * 0x537);
    }
    let bits = ((data << 10) | rem) ^ 0x5412;
    for (i, row) in g.iter_mut().enumerate().take(6) {
        row[8] = ((bits >> i) & 1) as u8;
    }
    g[7][8] = ((bits >> 6) & 1) as u8;
    g[8][8] = ((bits >> 7) & 1) as u8;
    g[8][7] = ((bits >> 8) & 1) as u8;
    for i in 9..15 {
        g[8][14 - i] = ((bits >> i) & 1) as u8;
    }
    for i in 0..8 {
        g[8][size - 1 - i] = ((bits >> i) & 1) as u8;
    }
    for i in 8..15 {
        g[size - 15 + i][8] = ((bits >> i) & 1) as u8;
    }
    g[size - 8][8] = 1;
}

fn compute_penalty(g: &[Vec<u8>], size: usize) -> usize {
    let mut pen = 0usize;
    for row in g.iter().take(size) {
        let mut col = row[0];
        let mut run = 1usize;
        for &cell in row.iter().skip(1).take(size - 1) {
            if cell == col {
                run += 1;
                if run == 5 {
                    pen += 3;
                } else if run > 5 {
                    pen += 1;
                }
            } else {
                col = cell;
                run = 1;
            }
        }
    }
    for c in 0..size {
        let mut col = g[0][c];
        let mut run = 1usize;
        for row in g.iter().skip(1).take(size - 1) {
            if row[c] == col {
                run += 1;
                if run == 5 {
                    pen += 3;
                } else if run > 5 {
                    pen += 1;
                }
            } else {
                col = row[c];
                run = 1;
            }
        }
    }
    for r in 0..size - 1 {
        for c in 0..size - 1 {
            let v = g[r][c];
            if v == g[r][c + 1] && v == g[r + 1][c] && v == g[r + 1][c + 1] {
                pen += 3;
            }
        }
    }
    for row in g.iter().take(size) {
        let mut bits = 0u16;
        for (c, &cell) in row.iter().enumerate().take(size) {
            bits = ((bits << 1) & 0x7FF) | u16::from(cell);
            if c >= 10 && (bits == 0x5D0 || bits == 0x05D) {
                pen += 40;
            }
        }
    }
    for c in 0..size {
        let mut bits = 0u16;
        for (r, row) in g.iter().enumerate().take(size) {
            bits = ((bits << 1) & 0x7FF) | u16::from(row[c]);
            if r >= 10 && (bits == 0x5D0 || bits == 0x05D) {
                pen += 40;
            }
        }
    }
    let dark: usize = g.iter().flatten().map(|&b| usize::from(b)).sum();
    let tot = size * size;
    pen += ((dark * 20).abs_diff(tot * 10) / tot) * 10;
    pen
}
