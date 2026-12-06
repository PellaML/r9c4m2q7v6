// Finite binary16 values in [0, 1] are integers in units of 2^-24.
const ONE: u64 = 1 << 24;

fn units(word: u16) -> u64 {
    let exponent = word >> 10;
    let fraction = u64::from(word & 0x03ff);
    if exponent == 0 {
        fraction
    } else {
        (1024 + fraction) << (exponent - 1)
    }
}

// Find the closest encoding, resolving an exact midpoint toward its even neighbor.
fn nearest(numerator: u64, denominator: u64) -> u16 {
    assert!(numerator <= ONE * denominator);
    let mut lower = 0;
    let mut upper = 0x3c00;
    while lower < upper {
        let middle = lower + (upper - lower) / 2;
        if units(middle) * denominator < numerator {
            lower = middle + 1;
        } else {
            upper = middle;
        }
    }
    if upper == 0 {
        return 0;
    }
    let above = units(upper) * denominator - numerator;
    let below = numerator - units(upper - 1) * denominator;
    if below < above || (below == above && upper % 2 == 1) {
        upper - 1
    } else {
        upper
    }
}

fn main() {
    let mut sources: Vec<u16> = (0..256).map(|i| nearest(i * units(0x1c04), 1)).collect();
    sources.extend([0x0000, 0x1001, 0x1200, 0x1c04, 0x3001, 0x37ff, 0x3bff, 0x3c00]);
    let mut pairs = Vec::new();
    for dst in [0, 0x3c00] {
        pairs.extend(sources.iter().map(|&src| (src, dst)));
    }
    pairs.extend([(0x1200, 0x3bff), (0x3401, 0x3500), (0x37ff, 0x3500)]);

    println!("[");
    for (index, (src, dst)) in pairs.into_iter().enumerate() {
        let complement = ONE - units(src);
        let rounded = nearest(units(nearest(complement, 1)) * units(dst), ONE);
        let wide = nearest(complement * units(dst), ONE);
        let separator = if index == 0 { "" } else { "," };
        println!("{separator}[{src},{dst},{rounded},{wide}]");
    }
    println!("]");
}
