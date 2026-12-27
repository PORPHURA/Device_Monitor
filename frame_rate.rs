const FRAME_EVENT: u32 = 0x3180_0318;
const RECORD_BYTES: usize = 64;
const DEBUG_ID_OFFSET: usize = 48;

#[derive(Clone, Copy, Default)]
struct Window {
    first: u64,
    last: u64,
    intervals: u64,
}

impl Window {
    fn add(&mut self, ticks: u64, seconds_per_tick: f64) -> Option<f64> {
        if ticks <= self.last {
            return None;
        }
        if self.last == 0 || (ticks - self.last) as f64 * seconds_per_tick > 2.0 {
            self.first = ticks;
            self.last = ticks;
            self.intervals = 0;
            return None;
        }
        self.last = ticks;
        self.intervals += 1;
        let duration = (ticks - self.first) as f64 * seconds_per_tick;
        if duration < 1.0 {
            return None;
        }
        let rate = self.intervals as f64 / duration;
        self.first = ticks;
        self.intervals = 0;
        Some(rate)
    }
}

pub struct FrameRate {
    windows: [Window; 3],
    seconds_per_tick: f64,
}

impl FrameRate {
    pub fn new(seconds_per_tick: f64) -> Self {
        Self { windows: [Window::default(); 3], seconds_per_tick }
    }

    pub fn ingest(&mut self, bytes: &[u8]) -> Option<f64> {
        let offset = event_offset(bytes)?;
        let mut rates = [None; 3];
        for record in bytes.get(offset..)?.chunks_exact(RECORD_BYTES) {
            let id = u32::from_le_bytes(record[DEBUG_ID_OFFSET..DEBUG_ID_OFFSET + 4].try_into().ok()?);
            if id & !3 != FRAME_EVENT {
                continue;
            }
            // Prefer unqualified events, then interval ends. Count each series separately.
            let series = match id & 3 {
                0 => 0,
                2 => 1,
                1 => 2,
                _ => continue,
            };
            let ticks = u64::from_le_bytes(record[..8].try_into().ok()?);
            if let Some(rate) = self.windows[series].add(ticks, self.seconds_per_tick) {
                rates[series] = Some(rate);
            }
        }
        rates.into_iter().flatten().next()
    }
}

fn event_offset(bytes: &[u8]) -> Option<usize> {
    const RAW_VERSION_2: [u8; 4] = 0x55aa_0200u32.to_le_bytes();
    const RAW_VERSION_3: [u8; 4] = 0x55aa_0300u32.to_le_bytes();
    const STACKSHOT: [u8; 4] = 0x59a2_5807u32.to_le_bytes();
    if bytes.starts_with(b"bplist") || bytes.starts_with(&STACKSHOT) || bytes.starts_with(&RAW_VERSION_3) {
        return None;
    }
    if !bytes.starts_with(&RAW_VERSION_2) {
        return Some(0);
    }
    let thread_count = u32::from_le_bytes(bytes.get(4..8)?.try_into().ok()?) as usize;
    let header_and_threads = thread_count.checked_mul(32)?.checked_add(288)?;
    let aligned = header_and_threads.checked_add(4095)? & !4095;
    (aligned <= bytes.len()).then_some(aligned)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(ticks: u64, id: u32) -> [u8; RECORD_BYTES] {
        let mut bytes = [0; RECORD_BYTES];
        bytes[..8].copy_from_slice(&ticks.to_le_bytes());
        bytes[DEBUG_ID_OFFSET..DEBUG_ID_OFFSET + 4].copy_from_slice(&id.to_le_bytes());
        bytes
    }

    #[test]
    fn reports_120_from_trace_without_counting_duplicate_or_unrelated_events() {
        let mut frame_rate = FrameRate::new(1.0 / 24_000_000.0);
        let mut bytes = vec![0; 4096];
        bytes[..4].copy_from_slice(&0x55aa_0200u32.to_le_bytes());
        for index in 0..=120 {
            let timestamp = 10_000_000 + index * 200_000;
            bytes.extend(record(timestamp, FRAME_EVENT | 1));
            bytes.extend(record(timestamp + 4, FRAME_EVENT | 2));
            bytes.extend(record(timestamp + 4, FRAME_EVENT | 2));
            bytes.extend(record(timestamp + 5, 0x3180_031c));
        }
        assert!((frame_rate.ingest(&bytes).unwrap() - 120.0).abs() < 0.01);
    }

    #[test]
    fn resets_after_long_idle_and_ignores_metadata_or_short_records() {
        let mut frame_rate = FrameRate::new(1e-9);
        assert_eq!(frame_rate.ingest(&record(1, FRAME_EVENT)), None);
        assert_eq!(frame_rate.ingest(&record(8_000_000_001, FRAME_EVENT)), None);
        assert_eq!(frame_rate.ingest(b"bplist00"), None);
        assert_eq!(frame_rate.ingest(&[0; 63]), None);
    }
}
