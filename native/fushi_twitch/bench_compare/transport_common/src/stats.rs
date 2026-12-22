//! Exact (nearest-rank) percentile summaries over raw samples.

use serde_json::{Value, json};

/// Summary of one set of samples, in the unit the samples were recorded in.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Summary {
    pub count: u64,
    pub min: u64,
    pub p50: u64,
    pub p95: u64,
    pub p99: u64,
    pub max: u64,
    pub mean: f64,
}

/// Sorts `samples` in place and summarizes them. Percentiles use the nearest-rank method:
/// the value at rank `ceil(p/100 * n)` (1-based), so they are always an observed sample.
pub fn summarize(samples: &mut [u64]) -> Summary {
    if samples.is_empty() {
        return Summary::default();
    }
    samples.sort_unstable();
    let n = samples.len();
    let rank = |p: usize| -> u64 {
        let index = (p * n).div_ceil(100).clamp(1, n) - 1;
        samples[index]
    };
    let total: u128 = samples.iter().map(|&s| s as u128).sum();
    Summary {
        count: n as u64,
        min: samples[0],
        p50: rank(50),
        p95: rank(95),
        p99: rank(99),
        max: samples[n - 1],
        mean: total as f64 / n as f64,
    }
}

impl Summary {
    pub fn to_json(&self) -> Value {
        json!({
            "count": self.count,
            "min": self.min,
            "p50": self.p50,
            "p95": self.p95,
            "p99": self.p99,
            "max": self.max,
            "mean": self.mean,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nearest_rank_percentiles_are_observed_samples() {
        let mut samples: Vec<u64> = (1..=100).rev().collect();
        let s = summarize(&mut samples);
        assert_eq!((s.count, s.min, s.max), (100, 1, 100));
        assert_eq!((s.p50, s.p95, s.p99), (50, 95, 99));
        assert!((s.mean - 50.5).abs() < 1e-9);
    }

    #[test]
    fn empty_and_single_sample_sets_are_handled() {
        assert_eq!(summarize(&mut []), Summary::default());
        let mut one = [7u64];
        let s = summarize(&mut one);
        assert_eq!((s.p50, s.p95, s.p99, s.min, s.max), (7, 7, 7, 7, 7));
    }
}
