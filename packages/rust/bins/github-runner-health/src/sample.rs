use std::collections::{HashMap, HashSet};

pub struct Unit {
    pub id: String,
    pub state: String,
    pub success: bool,
    pub entered: u64,
    pub started: u64,
    pub retries: u64,
}

pub type Sample = Result<Vec<Unit>, String>;

pub fn leader(output: Option<&str>) -> Result<&str, String> {
    output
        .map(|s| s.trim_end_matches('\n'))
        .filter(|s| !s.starts_with('0') && digits(s))
        .ok_or_else(|| "query failed - cannot determine container leader".into())
}

fn digits(value: &str) -> bool {
    !value.is_empty() && value.bytes().all(|b| b.is_ascii_digit())
}

pub fn parse(output: Option<&str>, expected: &[String]) -> Sample {
    let text = output.ok_or("query failed - cannot read runner units")?;
    let records: Vec<_> = text
        .split("\n\n")
        .map(|s| s.trim_matches('\n'))
        .filter(|s| !s.is_empty())
        .collect();
    if records.len() != expected.len() {
        return Err(format!(
            "unit count {} != expected {}",
            records.len(),
            expected.len()
        ));
    }
    let mut seen = HashSet::new();
    let mut units = Vec::new();
    let mut error = None;
    for (index, record) in records.into_iter().enumerate() {
        let fields: HashMap<_, _> = record.lines().filter_map(|s| s.split_once('=')).collect();
        let id = fields.get("Id").copied().unwrap_or_default();
        if id.is_empty() {
            error = Some(format!("missing field Id on unit #{}", index + 1));
        } else if !expected.iter().any(|name| name == id) {
            error = Some(format!("unexpected unit {id}"));
        } else if !seen.insert(id) {
            error = Some(format!("duplicate unit {id}"));
        } else {
            match unit(id, &fields) {
                Ok((_, load)) if load != "loaded" && error.is_none() => {
                    error = Some(format!("unit {id} is {load}"));
                }
                Ok((value, _)) => units.push(value),
                Err(reason) => error = Some(reason),
            }
        }
    }
    error.map_or(Ok(units), Err)
}

fn unit<'a>(id: &str, fields: &HashMap<&str, &'a str>) -> Result<(Unit, &'a str), String> {
    let field = |key: &str| {
        fields
            .get(key)
            .copied()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| format!("missing field {key} on unit {id}"))
    };
    let number = |key: &str| {
        let value = field(key)?;
        if !digits(value) {
            return Err(format!("invalid field {key} on unit {id}"));
        }
        Ok(value.parse().unwrap_or(u64::MAX))
    };
    // The last malformed property in the original watchdog's validation order wins.
    let retries = number("NRestarts")?;
    let started = number("InactiveExitTimestampMonotonic")?;
    let entered = number("ActiveEnterTimestampMonotonic")?;
    let success = field("Result")? == "success";
    let state = field("ActiveState")?.into();
    let load = field("LoadState")?;
    Ok((
        Unit {
            id: id.into(),
            state,
            success,
            entered,
            started,
            retries,
        },
        load,
    ))
}
