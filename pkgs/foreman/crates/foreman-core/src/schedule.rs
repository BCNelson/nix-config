//! Cron parsing for `triggers: [{cron: ...}]`. Seconds are optional, so both
//! `0 9 * * *` and `0 0 9 * * *` work; times are UTC unless a timezone is
//! given.

use chrono::{DateTime, Utc};
use croner::Cron;
use croner::parser::{CronParser, Seconds};

pub fn parse_cron(pattern: &str) -> Result<Cron, String> {
    CronParser::builder()
        .seconds(Seconds::Optional)
        .build()
        .parse(pattern)
        .map_err(|e| e.to_string())
}

/// The first fire time strictly after `after`.
pub fn next_fire(pattern: &str, timezone: Option<&str>, after: DateTime<Utc>) -> Result<DateTime<Utc>, String> {
    let cron = parse_cron(pattern)?;
    match timezone {
        None | Some("UTC") => cron.find_next_occurrence(&after, false).map_err(|e| e.to_string()),
        Some(tz) => {
            let tz: chrono_tz::Tz = tz.parse().map_err(|_| format!("unknown timezone `{tz}`"))?;
            let local = after.with_timezone(&tz);
            cron.find_next_occurrence(&local, false).map(|t| t.with_timezone(&Utc)).map_err(|e| e.to_string())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    #[test]
    fn next_fire_times() {
        let t = Utc.with_ymd_and_hms(2026, 11, 28, 8, 30, 0).unwrap();
        assert_eq!(next_fire("0 9 * * *", None, t).unwrap(), Utc.with_ymd_and_hms(2026, 11, 28, 9, 0, 0).unwrap());
        assert_eq!(next_fire("30 0 9 * * *", None, t).unwrap(), Utc.with_ymd_and_hms(2026, 11, 28, 9, 0, 30).unwrap());
        // 09:00 in Denver is 16:00 UTC in November.
        assert_eq!(
            next_fire("0 9 * * *", Some("America/Denver"), t).unwrap(),
            Utc.with_ymd_and_hms(2026, 11, 28, 16, 0, 0).unwrap()
        );
        assert!(parse_cron("not cron").is_err());
    }
}
