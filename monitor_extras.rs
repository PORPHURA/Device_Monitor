use std::{collections::HashMap, sync::{Arc, Mutex}};

use idevice::{diagnostics_relay::DiagnosticsRelayClient, dvt::{
    message::AuxValue, remote_server::OwnedChannel,
}};
use plist::Dictionary;
use tokio::task::JoinHandle;
use tokio::sync::watch;

use super::{AdapterHandle, Duration, IdeviceFfiError, RemoteServerClient, RsdHandshakeHandle,
    RsdService, Value, null_mut, output_plist, run_sync_local};

pub struct MonitorExtras {
    updates: Arc<Mutex<Dictionary>>,
    tasks: Vec<JoinHandle<()>>,
    gauge_target: watch::Sender<(Vec<u32>, u64)>,
}

impl Drop for MonitorExtras {
    fn drop(&mut self) {
        for task in &self.tasks {
            task.abort();
        }
    }
}

fn signed_field(value: Option<&Value>) -> Option<i64> {
    let value = value?;
    value.as_signed_integer().or_else(|| value.as_unsigned_integer().map(|raw| raw as i64))
}

fn cpu_registry_nodes(value: &Value, depth: usize, remaining: &mut usize, output: &mut Dictionary) {
    if depth > 12 || *remaining == 0 { return; }
    *remaining -= 1;
    match value {
        Value::Array(values) => {
            for value in values { cpu_registry_nodes(value, depth + 1, remaining, output); }
        }
        Value::Dictionary(fields) => {
            let numeric = |value: &Value| value.as_unsigned_integer().or_else(|| {
                let bytes: [u8; 4] = value.as_data()?.try_into().ok()?;
                Some(u32::from_le_bytes(bytes) as u64)
            });
            let index = fields.get("logical-cpu-id").and_then(numeric).filter(|index| *index < 256);
            let cluster = fields.get("cluster-type").and_then(|type_value| {
                let character = type_value.as_string()
                    .and_then(|text| (text.len() == 1).then(|| text.as_bytes()[0] as u64))
                    .or_else(|| numeric(type_value))
                    .or_else(|| type_value.as_data().and_then(|bytes| {
                        if bytes.len() == 1 { Some(bytes[0] as u64) } else { None }
                    }));
                match character { Some(69) => Some("E"), Some(80) => Some("P"), Some(83) => Some("S"), _ => None }
            });
            if let (Some(index), Some(cluster)) = (index, cluster) {
                let key = index.to_string();
                let value = Value::String(cluster.into());
                if output.get(&key).is_some_and(|old| old != &value) {
                    output.insert(key, Value::Boolean(false));
                } else { output.insert(key, value); }
            }
            for (_, value) in fields { cpu_registry_nodes(value, depth + 1, remaining, output); }
        }
        _ => {}
    }
}

async fn cpu_registry(mut client: DiagnosticsRelayClient, updates: Arc<Mutex<Dictionary>>) {
    let response = tokio::time::timeout(Duration::from_secs(2),
        client.ioregistry(Some("IODeviceTree"), Some("cpus"), None)).await;
    let mut types = Dictionary::new();
    let status = match response {
        Ok(Ok(Some(rows))) => {
            let mut remaining = 2048;
            cpu_registry_nodes(&Value::Dictionary(rows), 0, &mut remaining, &mut types);
            if types.is_empty() { "no-logical-ids" } else { "reported-logical-ids" }
        }
        _ => "registry-unavailable",
    };
    if let Ok(mut values) = updates.lock() {
        values.insert("cpuRegistryProbe".into(), Value::String(status.into()));
        if !types.is_empty() { values.insert("cpuRegistryTypes".into(), Value::Dictionary(types)); }
    }
}

async fn battery(mut client: DiagnosticsRelayClient, updates: Arc<Mutex<Dictionary>>) {
    loop {
        let query = async {
            let info = match client.ioregistry(None, None, Some("IOPMPowerSource")).await? {
                Some(info) if !info.is_empty() => info,
                _ => client.ioregistry(None, Some("AppleSmartBattery"), None).await?.unwrap_or_default(),
            };
            let mut values = Dictionary::new();
            let nested = info.get("BatteryData").and_then(Value::as_dictionary);
            let lookup = |key| info.get(key).or_else(|| nested.and_then(|fields| fields.get(key)));
            if let Some(voltage) = signed_field(lookup("Voltage")) {
                values.insert("batteryVoltage".into(), Value::Real(voltage as f64 / 1000.0));
            }
            for (key, target) in [("InstantAmperage", "batteryCurrent"), ("CycleCount", "batteryCycles"),
                                  ("DesignCapacity", "batteryDesign"), ("AppleRawCurrentCapacity", "batteryRemaining")] {
                if let Some(number) = signed_field(lookup(key)) {
                    values.insert(target.into(), Value::Integer(number.into()));
                }
            }
            let capacity = ["FullChargeCapacity", "NominalChargeCapacity", "AppleRawMaxCapacity"]
                .into_iter().filter_map(|key| signed_field(lookup(key))).find(|number| *number > 0);
            if let Some(capacity) = capacity {
                values.insert("batteryFull".into(), Value::Integer(capacity.into()));
            }
            let mut temperature = signed_field(lookup("Temperature"));
            if temperature.is_none() {
                temperature = client.ioregistry(None, None, Some("AppleSmartBatteryPack")).await.ok().flatten()
                    .as_ref().and_then(|pack| pack.get("BatteryData"))
                    .and_then(Value::as_dictionary).and_then(|data| signed_field(data.get("Temperature")));
            }
            if let Some(temperature) = temperature {
                values.insert("batteryTemperature".into(), Value::Real(temperature as f64 / 100.0));
            }
            for (key, target) in [("IsCharging", "batteryCharging"), ("ExternalConnected", "batteryExternal"),
                                  ("FullyCharged", "batteryFullyCharged")] {
                let value = info.get(key);
                if let Some(flag) = value.and_then(Value::as_boolean).or_else(|| signed_field(value).map(|v| v != 0)) {
                    values.insert(target.into(), Value::Boolean(flag));
                }
            }
            Ok::<_, idevice::IdeviceError>(values)
        };
        let Ok(Ok(values)) = tokio::time::timeout(Duration::from_secs(3), query).await else { return; };
        if let Ok(mut updates) = updates.lock() {
            for (key, value) in values { updates.insert(key, value); }
        }
        tokio::time::sleep(Duration::from_secs(5)).await;
    }
}

type DeviceInfoChannel = OwnedChannel<Box<dyn idevice::ReadWrite>>;

async fn device_info_rows(info: &mut DeviceInfoChannel, method: &str) -> Option<Vec<Value>> {
    tokio::time::timeout(Duration::from_secs(2), info.call_method_with_reply(Some(method), None))
        .await.ok()?.ok()?.data?.into_array()
}

fn attribute_names(values: Option<Vec<Value>>) -> Vec<String> {
    values.unwrap_or_default().into_iter().filter_map(Value::into_string).collect()
}

struct AppOwner {
    key: String,
    title: String,
    name: String,
    executable: String,
}

fn app_root(path: &str) -> Option<&str> {
    if !path.starts_with('/') { return None; }
    let end = path.find(".app/")? + ".app".len();
    Some(&path[..end])
}

fn app_owners(rows: &[Value]) -> HashMap<u32, AppOwner> {
    let mut main_apps = HashMap::new();
    for fields in rows.iter().filter_map(Value::as_dictionary) {
        let Some(path) = fields.get("realAppName").and_then(Value::as_string) else { continue; };
        let Some(root) = app_root(path) else { continue; };
        if path.rsplit_once('/').map(|(parent, _)| parent) == Some(root)
            && fields.get("isApplication").and_then(Value::as_boolean) == Some(true)
        {
            if let Some(id) = fields.get("bundleIdentifier").and_then(Value::as_string)
                .filter(|id| !id.is_empty() && *id != "$null") {
                main_apps.insert(root, id);
            }
        }
    }
    rows.iter().filter_map(Value::as_dictionary).filter_map(|fields| {
        let pid = process_pid(fields.get("pid")?).filter(|pid| *pid > 0)?;
        let name = fields.get("name").and_then(Value::as_string).unwrap_or_default();
        let path = fields.get("realAppName").and_then(Value::as_string).unwrap_or_default();
        let executable = path.rsplit('/').next().unwrap_or_default();
        let root = app_root(path);
        let bundle = fields.get("bundleIdentifier").and_then(Value::as_string)
            .filter(|id| !id.is_empty() && *id != "$null");
        let (key, title) = if let Some(root) = root {
            let title = root.rsplit('/').next()?.strip_suffix(".app")?;
            let key = main_apps.get(root).map(|id| format!("bundle:{id}"))
                .unwrap_or_else(|| format!("path:{root}"));
            (key, title)
        } else if fields.get("isApplication").and_then(Value::as_boolean) == Some(true) {
            let id = bundle?;
            (format!("bundle:{id}"), if name.is_empty() { id } else { name })
        } else {
            return None;
        };
        Some((pid, AppOwner { key, title: title.into(), name: name.into(), executable: executable.into() }))
    }).collect()
}

fn attach_app_owners(snapshot: &mut Dictionary, owners: &HashMap<u32, AppOwner>) -> usize {
    let mut mapped = 0;
    for (_, value) in snapshot.iter_mut() {
        let Some(row) = value.as_dictionary_mut() else { continue; };
        let Some(owner) = row.get("pid").and_then(process_pid).and_then(|pid| owners.get(&pid)) else { continue; };
        let Some(name) = row.get("name").and_then(Value::as_string) else { continue; };
        // Matching the executable name as well as the PID guards against PID reuse
        // between the slower identity refreshes and the live performance samples.
        if name != owner.name && name != owner.executable { continue; }
        row.insert("appGroupKey".into(), Value::String(owner.key.clone()));
        row.insert("appGroupName".into(), Value::String(owner.title.clone()));
        mapped += 1;
    }
    mapped
}

async fn refresh_app_owners(mut info: Option<DeviceInfoChannel>, owners: &Mutex<HashMap<u32, AppOwner>>) {
    let Some(info) = &mut info else { return std::future::pending().await; };
    loop {
        let request = info.call_method_with_reply(Some("runningProcesses"), None);
        tokio::pin!(request);
        let reply = match tokio::time::timeout(Duration::from_secs(2), &mut request).await {
            Ok(reply) => reply,
            Err(_) => {
                if let Ok(mut owners) = owners.lock() { owners.clear(); }
                // Keep at most one request in flight when the service stalls.
                request.await
            }
        };
        let latest = reply.ok().and_then(|message| message.data).and_then(Value::into_array);
        if let Ok(mut owners) = owners.lock() {
            *owners = latest.map(|rows| app_owners(&rows)).unwrap_or_default();
        }
        tokio::time::sleep(Duration::from_secs(5)).await;
    }
}

async fn open_gauge(server: &mut RemoteServerClient<Box<dyn idevice::ReadWrite>>, service: &str) -> Option<DeviceInfoChannel> {
    tokio::time::timeout(Duration::from_secs(2), server.make_channel(service))
        .await.ok()?.ok().map(|channel| channel.detach())
}

fn gauge_args(pids: &[u32]) -> Vec<AuxValue> {
    vec![AuxValue::archived_value(Value::Array(pids.iter().map(|pid| Value::Integer((*pid).into())).collect()))]
}

fn gauge_record(value: &Value, pid: u32) -> Option<&Dictionary> {
    let fields = value.as_dictionary()?;
    if let Some(row) = fields.get(&pid.to_string()) { return row.as_dictionary(); }
    if fields.keys().any(|key| key.parse::<u32>().is_ok()) { return None; }
    if let Some(other) = fields.get("pid").and_then(process_pid) {
        if other != pid { return None; }
    }
    Some(fields)
}

fn gauge_batch_record(value: &Value, pid: u32, count: usize) -> Option<&Dictionary> {
    if count == 1 { return gauge_record(value, pid); }
    value.as_dictionary()?.get(&pid.to_string())?.as_dictionary()
}

fn gauge_number(fields: &Dictionary, key: &str) -> Option<f64> {
    let value = fields.get(key)?;
    value.as_real().or_else(|| value.as_unsigned_integer().map(|number| number as f64))
        .filter(|number| number.is_finite() && *number >= 0.0)
}

async fn gauge_samples(mut channel: Option<DeviceInfoChannel>, updates: &Mutex<Dictionary>, interval: u32,
                       target: watch::Receiver<(Vec<u32>, u64)>, network: bool) {
    let output_key = if network { "processNetwork" } else { "processEnergy" };
    let report = |generation: u64, rows: Dictionary| {
        if target.borrow().1 != generation { return; }
        let batch = [("generation", Value::Integer(generation.into())), ("rows", Value::Dictionary(rows))]
            .into_iter().collect();
        if let Ok(mut values) = updates.lock() { values.insert(output_key.into(), Value::Dictionary(batch)); }
    };
    let statuses = |pids: &[u32], status: &str| {
        pids.iter().map(|pid| {
            let record = [("status", Value::String(status.into()))].into_iter().collect();
            (pid.to_string(), Value::Dictionary(record))
        }).collect()
    };
    // Keep the watcher independent of the RPC queue and its bounded timeouts.
    let mut watch_target = target.clone();
    while let Ok(()) = watch_target.changed().await {
        let (pids, generation) = watch_target.borrow_and_update().clone();
        if pids.is_empty() { continue; }
        let Some(gauge) = channel.as_mut() else {
            report(generation, statuses(&pids, "unavailable"));
            continue;
        };
        let start = if network {
            tokio::time::timeout(Duration::from_secs(2),
                gauge.call_method_with_reply(Some("startSamplingForPIDs:"), Some(gauge_args(&pids))))
                .await.is_ok_and(|reply| reply.is_ok())
        } else {
            tokio::time::timeout(Duration::from_secs(2),
                gauge.call_method(Some("startSamplingForPIDs:"), Some(gauge_args(&pids)), false))
                .await.is_ok_and(|reply| reply.is_ok())
        };
        if !start {
            report(generation, statuses(&pids, "startFailed"));
            channel = None;
            continue;
        }
        let mut baselines: HashMap<u32, (std::time::Instant, Option<u64>, Option<u64>)> = HashMap::new();
        let mut first = true;
        let mut failed = false;
        while { let current = target.borrow(); current.1 == generation && current.0 == pids } {
            let mut args = vec![AuxValue::archived_value(Value::Dictionary(Dictionary::new()))];
            args.extend(gauge_args(&pids));
            let reply = tokio::time::timeout(Duration::from_secs(2),
                gauge.call_method_with_reply(Some("sampleAttributes:forPIDs:"), Some(args))).await;
            let Ok(Ok(reply)) = reply else { failed = true; break; };
            // The network provider's initial reply can belong to the previous query.
            if !(first && network) {
                let mut rows = Dictionary::new();
                for &pid in &pids {
                    let mut row = Dictionary::new();
                    if let Some(fields) = reply.data.as_ref().and_then(|value| gauge_batch_record(value, pid, pids.len())) {
                        if network {
                            let now = std::time::Instant::now();
                            let rx = fields.get("net.rx.bytes").and_then(Value::as_unsigned_integer);
                            let tx = fields.get("net.tx.bytes").and_then(Value::as_unsigned_integer);
                            for (key, count) in [("netRxBytes", rx), ("netTxBytes", tx),
                                ("netRxPackets", fields.get("net.rx.packets").and_then(Value::as_unsigned_integer)),
                                ("netTxPackets", fields.get("net.tx.packets").and_then(Value::as_unsigned_integer))] {
                                if let Some(count) = count { row.insert(key.into(), Value::Integer(count.into())); }
                            }
                            if let Some((before, old_rx, old_tx)) = baselines.get(&pid).copied() {
                                let elapsed = now.duration_since(before).as_secs_f64();
                                for (key, after, before) in [("netDown", rx, old_rx), ("netUp", tx, old_tx)] {
                                    if let Some(delta) = after.zip(before).and_then(|(a, b)| a.checked_sub(b)) {
                                        if elapsed > 0.0 { row.insert(key.into(), Value::Real(delta as f64 / elapsed)); }
                                    }
                                }
                            }
                            baselines.insert(pid, (now, rx, tx));
                        } else {
                            for (key, field) in [("energyCost", "energy.cost"), ("energyOverhead", "energy.overhead"),
                                ("energyCPU", "energy.cpu.cost"), ("energyGPU", "energy.gpu.cost"),
                                ("energyNetwork", "energy.networking.cost")] {
                                if let Some(number) = gauge_number(fields, field) { row.insert(key.into(), Value::Real(number)); }
                            }
                        }
                    }
                    let state = if row.is_empty() { "noData" } else { "active" };
                    row.insert("status".into(), Value::String(state.into()));
                    rows.insert(pid.to_string(), Value::Dictionary(row));
                }
                report(generation, rows);
            }
            first = false;
            tokio::select! {
                _ = tokio::time::sleep(Duration::from_millis(u64::from(interval.max(1000)))) => {}
                _ = watch_target.changed() => { break; }
            }
        }
        if network && !failed {
            let stop = tokio::time::timeout(Duration::from_secs(2),
                gauge.call_method_with_reply(Some("stopSamplingForPIDs:"), Some(gauge_args(&pids)))).await;
            failed = !stop.is_ok_and(|reply| reply.is_ok());
        } else {
            let _ = tokio::time::timeout(Duration::from_secs(2),
                gauge.call_method(Some("stopSamplingForPIDs:"), Some(gauge_args(&pids)), false)).await;
        }
        if failed {
            report(generation, statuses(&pids, "readFailed"));
            channel = None;
        }
        // A change observed during the sleep must also wake the outer loop.
        let current = target.borrow();
        if current.1 != generation || current.0 != pids { watch_target.mark_changed(); }
    }
}

async fn process_gauges(server: &mut RemoteServerClient<Box<dyn idevice::ReadWrite>>, updates: &Mutex<Dictionary>,
                        interval: u32, mut target: watch::Receiver<(Vec<u32>, u64)>) {
    let _ = target.wait_for(|(pids, _)| !pids.is_empty()).await;
    let network = open_gauge(server, "com.apple.xcode.debug-gauge-data-providers.NetworkStatistics").await;
    let energy = open_gauge(server, "com.apple.xcode.debug-gauge-data-providers.Energy").await;
    target.mark_changed();
    tokio::join!(gauge_samples(network, updates, interval, target.clone(), true),
                 gauge_samples(energy, updates, interval, target, false));
}

async fn disk(mut server: RemoteServerClient<Box<dyn idevice::ReadWrite>>, updates: Arc<Mutex<Dictionary>>,
              interval: u32, target: watch::Receiver<(Vec<u32>, u64)>) {
    let mut info = tokio::time::timeout(Duration::from_secs(2), async {
        server.make_channel("com.apple.instruments.server.services.deviceinfo").await
            .map(|channel| channel.detach())
    }).await.ok().and_then(Result::ok);
    let (attributes, supported_process_attributes) = match &mut info {
        Some(info) => (
            attribute_names(device_info_rows(info, "sysmonSystemAttributes").await),
            attribute_names(device_info_rows(info, "sysmonProcessAttributes").await),
        ),
        None => (Vec::new(), Vec::new()),
    };
    // Keep the request order and canonical output keys together. Optional
    // counters are requested only when the device advertises them.
    let mut proc_fields: Vec<_> = ["pid", "name", "cpuUsage", "physFootprint"].into_iter()
        .map(|name| (name, supported_process_attributes.iter()
            .find(|item| item.eq_ignore_ascii_case(name)).cloned().unwrap_or_else(|| name.into())))
        .collect();
    for (name, aliases) in [
        ("diskBytesRead", ["diskBytesRead", "diskReadBytes"]),
        ("diskBytesWritten", ["diskBytesWritten", "diskWriteBytes"]),
    ] {
        if let Some(actual) = supported_process_attributes.iter()
            .find(|item| aliases.iter().any(|alias| item.eq_ignore_ascii_case(alias))) {
            proc_fields.push((name, actual.clone()));
        }
    }
    for name in ["uniqueID", "startAbsTime", "procAge", "cpuTotalUser", "cpuTotalSystem", "threadCount",
                 "memResidentSize", "intWakeups"] {
        if let Some(actual) = supported_process_attributes.iter().find(|item| item.eq_ignore_ascii_case(name)) {
            proc_fields.push((name, actual.clone()));
        }
    }
    let proc_keys: Vec<_> = proc_fields.iter().map(|(key, _)| *key).collect();
    let note = |message: &str| {
        if let Ok(mut updates) = updates.lock() {
            updates.insert("diskProbe".into(), Value::String(message.into()));
        }
    };
    if let Ok(mut updates) = updates.lock() {
        updates.insert("sysmontapAttributes".into(), Value::Array(attributes.iter().map(|s| Value::String(s.clone())).collect()));
        updates.insert("processAttributes".into(), Value::Array(proc_fields.iter().map(|(_, name)| Value::String(name.clone())).collect()));
        updates.insert("processProbe".into(), Value::String("等待进程数据…".into()));
        updates.insert("processes".into(), Value::Dictionary(Dictionary::new()));
        updates.insert("processAppMatches".into(), Value::Integer(0u64.into()));
    }
    let mut selected = attributes;
    let read = ["diskbytesread", "diskreadbytes", "totaldiskbytesread"];
    let write = ["diskbyteswritten", "diskbyteswrite", "diskwritebytes", "totaldiskbyteswritten"];
    let find = |attrs: &[String], aliases: &[&str]| attrs.iter().position(|name| {
        let normalized = name.to_ascii_lowercase();
        aliases.contains(&normalized.as_str())
    });
    if find(&selected, &read).is_none() || find(&selected, &write).is_none() {
        selected = vec!["diskBytesRead".into(), "diskBytesWritten".into()];
    }
    let (Some(read_index), Some(write_index)) = (find(&selected, &read), find(&selected, &write)) else { return; };
    let config = Value::Dictionary([
        ("ur", Value::Integer(u64::from(interval).into())), ("bm", Value::Integer(0i64.into())),
        ("procAttrs", Value::Array(proc_fields.into_iter().map(|(_, name)| Value::String(name)).collect())),
        ("sysAttrs", Value::Array(selected.iter().cloned().map(Value::String).collect())),
        ("cpuUsage", Value::Boolean(true)), ("physFootprint", Value::Boolean(true)),
        ("sampleInterval", Value::Integer((u64::from(interval) * 1_000_000).into())),
    ].into_iter().map(|(key, value)| (key.to_owned(), value)).collect());
    let setup = async {
        let mut tap = server.make_channel("com.apple.instruments.server.services.sysmontap").await?;
        tap.call_method(Some("setConfig:"), Some(vec![AuxValue::archived_value(config)]), false).await?;
        tap.call_method(Some("start"), None, false).await?;
        Ok::<_, idevice::IdeviceError>(tap.detach())
    };
    let Ok(Ok(mut tap)) = tokio::time::timeout(Duration::from_secs(4), setup).await else {
        note("Sysmontap 未接受读写计数请求");
        if let Ok(mut values) = updates.lock() {
            values.insert("processProbe".into(), Value::String("无法启动进程采样".into()));
        }
        return;
    };
    note("Sysmontap 尚未返回读写字节");
    // counts: messages, with-data, System rows, counter hits, Processes rows, other-shape samples.
    let mut counts = [0u64; 6];
    let mut shape_notes: Vec<String> = Vec::new();
    let mut process_shape_notes: Vec<String> = Vec::new();
    let mut record_shape_notes: Vec<String> = Vec::new();
    let mut shapes = 0u64;
    let owners = Mutex::new(HashMap::new());
    let samples = async {
        loop {
            let message = match tokio::time::timeout(Duration::from_secs(10), tap.read_message()).await {
                Ok(Ok(message)) => message,
                Ok(Err(_)) => { note("Sysmontap 读取失败"); break; },
                Err(_) => { note("Sysmontap 等待数据超时"); break; },
            };
            counts[0] += 1;
            if message.data.is_some() { counts[1] += 1; }
            let plain = || message.raw_data.as_deref()
                .and_then(|bytes| Value::from_reader(std::io::Cursor::new(bytes)).ok());
            let Some(data) = message.data.or_else(plain) else { counts[5] += 1; continue; };
            // Record the top-level shape of messages as they arrive (capped) so the UI
            // and captures can report what the device actually sends, even mid-run.
            if shapes < 12 {
                let shape = match &data {
                    Value::Dictionary(fields) => {
                        let mut keys: Vec<&str> = fields.keys().map(String::as_str).collect();
                        keys.sort();
                        keys.join(",")
                    }
                    Value::Array(items) => {
                        let mut inner = std::collections::BTreeSet::new();
                        for item in items.iter().take(3) {
                            if let Value::Dictionary(fields) = item {
                                for key in fields.keys() { inner.insert(key.as_str()); }
                            }
                        }
                        format!("array[{}]{{{}}}", items.len(), inner.iter().cloned().collect::<Vec<_>>().join(","))
                    }
                    _ => "other".to_string(),
                };
                if !shape_notes.contains(&shape) { shape_notes.push(shape); }
                shapes += 1;
                if let Ok(mut values) = updates.lock() {
                    values.insert("sysmontapMessageShapes".into(),
                        Value::Array(shape_notes.iter().map(|note| Value::String(note.clone())).collect()));
                }
            }
            let rows = data.as_array().map(Vec::as_slice).unwrap_or(std::slice::from_ref(&data));
            // The same sample carries a per-process table; publish it for the UI.
            // Accept it as a top-level key on any row, or nested one level deep.
            let mut process_snapshot = Dictionary::new();
            let mut has_process_table = false;
            let notes_before = process_shape_notes.len() + record_shape_notes.len();
            for row in rows {
                let Some(dict) = row.as_dictionary() else { counts[5] += 1; continue; };
                // The per-process dictionary is keyed "Processes" on most messages but
                // "Process" on others; accept both spellings.
                let table = dict.get("Processes")
                    .or_else(|| dict.get("Process"))
                    .or_else(|| dict.get("processes"));
                if let Some(table) = table {
                    counts[4] += 1;
                    has_process_table = true;
                    describe_processes(table, &mut process_shape_notes);
                    collect_processes(table, &proc_keys, &mut process_snapshot, &mut record_shape_notes);
                    continue;
                }
                // Some builds nest the table under a different wrapper key.
                for value in dict.values() {
                    if let Value::Dictionary(inner) = value {
                        let nested = inner.get("Processes")
                            .or_else(|| inner.get("Process"))
                            .or_else(|| inner.get("processes"));
                        if let Some(table) = nested {
                            counts[4] += 1;
                            has_process_table = true;
                            describe_processes(table, &mut process_shape_notes);
                            collect_processes(table, &proc_keys, &mut process_snapshot, &mut record_shape_notes);
                            break;
                        }
                    }
                }
            }
            if notes_before != process_shape_notes.len() + record_shape_notes.len() {
                let mut notes = process_shape_notes.clone();
                notes.extend(record_shape_notes.iter().map(|note| format!("value:{}", note)));
                if let Ok(mut values) = updates.lock() {
                    values.insert("processShapeNotes".into(),
                        Value::Array(notes.iter().map(|note| Value::String(note.clone())).collect()));
                }
            }
            if !process_snapshot.is_empty() {
                let mapped = owners.lock().map(|owners| attach_app_owners(&mut process_snapshot, &owners)).unwrap_or(0);
                if let Ok(mut values) = updates.lock() {
                    values.insert("processes".into(), Value::Dictionary(process_snapshot));
                    values.insert("processAppMatches".into(), Value::Integer((mapped as u64).into()));
                    values.insert("processProbe".into(), Value::String("进程通道已启动".into()));
                }
            } else if has_process_table || counts[0] == 8 && counts[4] == 0 {
                if let Ok(mut values) = updates.lock() {
                    values.insert("processProbe".into(), Value::String("尚未收到可用的进程样本".into()));
                }
            }
            for row in rows {
                let Some(dict) = row.as_dictionary() else { continue; };
                let Some(system) = dict.get("System") else { continue; };
                counts[2] += 1;
                let counters = match system {
                    Value::Array(a) => (a.get(read_index), a.get(write_index)),
                    Value::Dictionary(d) => (d.get(&selected[read_index]), d.get(&selected[write_index])),
                    _ => continue,
                };
                if let (Some(read), Some(write), Ok(mut updates)) = (
                    counters.0.and_then(Value::as_unsigned_integer), counters.1.and_then(Value::as_unsigned_integer), updates.lock()
                ) {
                    updates.insert("diskReadBytes".into(), Value::Integer(read.into()));
                    updates.insert("diskWriteBytes".into(), Value::Integer(write.into()));
                    counts[3] += 1;
                }
            }
        }
    };
    let auxiliary = async {
        tokio::join!(refresh_app_owners(info, &owners),
            process_gauges(&mut server, &updates, interval, target));
    };
    tokio::select! { _ = samples => {}, _ = auxiliary => {} }
    if let Ok(mut updates) = updates.lock() {
        updates.insert("processProbe".into(), Value::String("进程采样流已停止".into()));
        updates.insert("processes".into(), Value::Dictionary(Dictionary::new()));
        updates.insert("processAppMatches".into(), Value::Integer(0u64.into()));
        updates.insert("sysmontapRows".into(), Value::Array(counts.iter().take(4).map(|value| Value::Integer((*value).into())).collect()));
        updates.insert("sysmontapShapes".into(), Value::Array(counts.iter().skip(4).map(|value| Value::Integer((*value).into())).collect()));
        updates.insert("sysmontapMessageShapes".into(), Value::Array(shape_notes.iter().map(|note| Value::String(note.clone())).collect()));
    }
}

// Sysmontap process rows come in two shapes across iOS versions: an array of
// dictionaries keyed by attribute name, or a pid -> [values] mapping aligned
// with the requested procAttrs order. Handle both.
/// Describes the shape of a sysmontap Processes value so the UI can report what the
/// device actually sends when no rows come out.
fn describe_processes(data: &Value, notes: &mut Vec<String>) {
    if notes.len() >= 4 { return; }
    let shape = match data {
        Value::Dictionary(fields) => {
            let pid_keys = fields.keys().filter(|key| key.parse::<u32>().is_ok()).count();
            format!("dict: {} PID keys, {} other keys", pid_keys, fields.len() - pid_keys)
        }
        Value::Array(items) => {
            let inner = items.first().map(|item| match item {
                Value::Dictionary(fields) => {
                    let mut keys: Vec<&str> = fields.keys().map(String::as_str).collect();
                    keys.sort();
                    keys.join(",")
                }
                Value::Array(pair) => format!("array[{}]", pair.len()),
                other => format!("{:?}", std::mem::discriminant(other)),
            }).unwrap_or_default();
            format!("array[{}]{{{}}}", items.len(), inner)
        }
        other => format!("{:?}", std::mem::discriminant(other)),
    };
    if !notes.contains(&shape) { notes.push(shape); }
}

fn collect_processes(data: &Value, attributes: &[&str], output: &mut Dictionary,
                     record_shape_notes: &mut Vec<String>) {
    match data {
        Value::Dictionary(fields) => {
            if let Some(table) = fields.get("Processes").or_else(|| fields.get("Process")).or_else(|| fields.get("processes")) {
                collect_processes(table, attributes, output, record_shape_notes);
                return;
            }
            // A pid-keyed map of process records, e.g. {"1": {...}, "101": {...}}.
            // Identify it by numeric keys rather than by inspecting every value, so
            // a single non-record entry cannot discard the whole table.
            let mut pid_map = false;
            for (key, value) in fields {
                if let Ok(pid) = key.parse::<u32>() {
                    pid_map = true;
                    emit_process_row(Some(pid), value, attributes, output);
                }
            }
            if pid_map { return; }
            if emit_process_row(None, data, attributes, output) { return; }
            // Report the shape of the first value so a mismatch stays visible.
            if record_shape_notes.len() < 3 {
                if let Some((_, value)) = fields.iter().next() {
                    let shape = match value {
                        Value::Dictionary(record) => {
                            let mut keys: Vec<&str> = record.keys().map(String::as_str).collect();
                            keys.sort();
                            keys.truncate(6);
                            format!("record{{{}}}", keys.join(","))
                        }
                        other => format!("{:?}", std::mem::discriminant(other)),
                    };
                    if !record_shape_notes.contains(&shape) { record_shape_notes.push(shape); }
                }
            }
            for value in fields.values() {
                if matches!(value, Value::Array(_) | Value::Dictionary(_)) {
                    collect_processes(value, attributes, output, record_shape_notes);
                }
            }
        }
        Value::Array(items) => {
            for row in items {
                match row {
                    Value::Array(pair) if pair.len() == 2
                        && matches!(&pair[1], Value::Array(_) | Value::Dictionary(_)) => {
                        if let Some(pid) = process_pid(&pair[0]) {
                            emit_process_row(Some(pid), &pair[1], attributes, output);
                        }
                    }
                    Value::Array(_) | Value::Dictionary(_) => {
                        emit_process_row(None, row, attributes, output);
                    }
                    _ => {}
                }
            }
        }
        _ => {}
    }
}

fn attribute_value<'a>(fields: &'a Dictionary, name: &str) -> Option<&'a Value> {
    fields.get(name).or_else(|| {
        fields.iter().find(|(key, _)| key.eq_ignore_ascii_case(name)).map(|(_, value)| value)
    })
}

fn process_pid(value: &Value) -> Option<u32> {
    value.as_unsigned_integer().and_then(|pid| u32::try_from(pid).ok())
        .or_else(|| value.as_string()?.parse().ok())
}

fn emit_process_row(pid: Option<u32>, values: &Value, attributes: &[&str], output: &mut Dictionary) -> bool {
    let get = |name: &str| match values {
        Value::Array(items) => attributes.iter().position(|key| *key == name).and_then(|index| items.get(index)),
        Value::Dictionary(fields) => attribute_value(fields, name).or_else(|| {
            let alias = match name {
                "diskBytesRead" => "diskReadBytes",
                "diskBytesWritten" => "diskWriteBytes",
                _ => return None,
            };
            attribute_value(fields, alias)
        }),
        _ => None,
    };
    if !matches!(values, Value::Array(_) | Value::Dictionary(_)) { return false; }
    let Some(pid) = pid.or_else(|| get("pid").and_then(process_pid)) else { return false; };
    let mut record = Dictionary::new();
    record.insert("pid".into(), Value::Integer(pid.into()));
    if let Some(name) = get("name").and_then(Value::as_string).filter(|name| !name.is_empty() && *name != "$null") {
        record.insert("name".into(), Value::String(name.into()));
    }
    if let Some(value) = get("cpuUsage") {
        let usage = value.as_real().or_else(|| value.as_unsigned_integer().map(|n| n as f64));
        if let Some(usage) = usage.filter(|n| n.is_finite() && *n >= 0.0) {
            record.insert("cpuUsage".into(), Value::Real(usage));
        }
    }
    for name in ["physFootprint", "diskBytesRead", "diskBytesWritten", "uniqueID", "startAbsTime",
                 "procAge", "cpuTotalUser", "cpuTotalSystem", "threadCount", "memResidentSize", "intWakeups"] {
        if let Some(bytes) = get(name).and_then(Value::as_unsigned_integer) {
            record.insert(name.into(), Value::Integer(bytes.into()));
        }
    }
    output.insert(pid.to_string(), Value::Dictionary(record));
    true
}

#[cfg(test)]
mod process_tests {
    use super::*;

    #[test]
    fn decodes_gauge_pid_maps_and_rejects_unrelated_rows() {
        let network = Value::Dictionary([
            ("pid", Value::Integer(42u32.into())),
            ("net.rx.bytes", Value::Integer(1234u64.into())),
            ("net.tx.bytes", Value::Integer(0u64.into())),
        ].into_iter().collect());
        let mapped = Value::Dictionary([("42", network.clone())].into_iter().collect());
        assert_eq!(gauge_number(gauge_record(&mapped, 42).unwrap(), "net.rx.bytes"), Some(1234.0));
        assert_eq!(gauge_number(gauge_record(&network, 42).unwrap(), "net.tx.bytes"), Some(0.0));
        assert!(gauge_record(&mapped, 43).is_none());
        assert!(gauge_record(&network, 43).is_none());
        let energy = Value::Dictionary([
            ("energy.cost", Value::Real(23.5)),
            ("energy.overhead", Value::Real(-1.0)),
        ].into_iter().collect());
        let row = gauge_record(&energy, 42).unwrap();
        assert_eq!(gauge_number(row, "energy.cost"), Some(23.5));
        assert_eq!(gauge_number(row, "energy.overhead"), None);
    }

    #[test]
    fn batch_gauges_require_pid_keys_and_keep_samples_separate() {
        let reading = |bytes: u64| Value::Dictionary([
            ("net.rx.bytes", Value::Integer(bytes.into())),
        ].into_iter().collect());
        let batch = Value::Dictionary([("42", reading(120)), ("43", reading(900))].into_iter().collect());
        assert_eq!(gauge_number(gauge_batch_record(&batch, 42, 2).unwrap(), "net.rx.bytes"), Some(120.0));
        assert_eq!(gauge_number(gauge_batch_record(&batch, 43, 2).unwrap(), "net.rx.bytes"), Some(900.0));
        assert!(gauge_batch_record(&batch, 44, 2).is_none());
        assert!(gauge_batch_record(&reading(120), 42, 2).is_none());
    }

    #[test]
    fn preserves_process_identity_and_duration_counters_as_integers() {
        let row = Value::Array([42u64, 9_007_199_254_740_993, 35_000_000_000, 900_000_000, 200_000_000]
            .into_iter().map(|value| Value::Integer(value.into())).collect());
        let mut output = Dictionary::new();
        assert!(emit_process_row(None, &row,
            &["pid", "uniqueID", "procAge", "cpuTotalUser", "cpuTotalSystem"], &mut output));
        let values = output["42"].as_dictionary().unwrap();
        assert_eq!(values["uniqueID"].as_unsigned_integer(), Some(9_007_199_254_740_993));
        assert_eq!(values["procAge"].as_unsigned_integer(), Some(35_000_000_000));
        assert_eq!(values["cpuTotalUser"].as_unsigned_integer(), Some(900_000_000));
        assert_eq!(values["cpuTotalSystem"].as_unsigned_integer(), Some(200_000_000));
    }

    #[test]
    fn accepts_pid_keyed_sysmontap_arrays_in_request_order() {
        let row = |usage| Value::Array(vec![Value::String("WebContent".into()),
            Value::Real(usage), Value::Integer(4096u64.into())]);
        let table = Value::Dictionary([
            ("123", row(21.5)),
            ("124", row(0.0)),
            ("metadata", Value::Boolean(true)),
        ].into_iter().collect());
        let mut output = Dictionary::new();
        collect_processes(&table, &["name", "cpuUsage", "physFootprint"], &mut output, &mut Vec::new());
        assert_eq!(output.len(), 2);
        let first = output["123"].as_dictionary().unwrap();
        assert_eq!(first["pid"].as_unsigned_integer(), Some(123));
        assert_eq!(first["name"].as_string(), Some("WebContent"));
        assert_eq!(first["cpuUsage"].as_real(), Some(21.5));
        assert_eq!(first["physFootprint"].as_unsigned_integer(), Some(4096));
        assert_eq!(output["124"].as_dictionary().unwrap()["cpuUsage"].as_real(), Some(0.0));
    }

    #[test]
    fn accepts_named_and_paired_process_rows_with_optional_fields() {
        let named = Value::Dictionary([
            ("PID", Value::String("86".into())),
            ("Name", Value::String("worker".into())),
            ("diskReadBytes", Value::Integer(0u64.into())),
        ].into_iter().collect());
        let paired = Value::Array(vec![Value::Integer(91u32.into()),
            Value::Array(vec![Value::String("$null".into()), Value::Real(f64::NAN)])]);
        let mut output = Dictionary::new();
        collect_processes(&Value::Array(vec![named, paired]), &["name", "cpuUsage"],
            &mut output, &mut Vec::new());
        assert_eq!(output.len(), 2);
        assert_eq!(output["86"].as_dictionary().unwrap()["diskBytesRead"].as_unsigned_integer(), Some(0));
        let second = output["91"].as_dictionary().unwrap();
        assert!(!second.contains_key("name"));
        assert!(!second.contains_key("cpuUsage"));
    }

    #[test]
    fn groups_extensions_by_host_bundle_and_leaves_shared_services_unassigned() {
        let process = |pid: u32, name: &str, path: &str, bundle: &str, is_app| {
            Value::Dictionary([
                ("pid", Value::Integer(pid.into())),
                ("name", Value::String(name.into())),
                ("realAppName", Value::String(path.into())),
                ("bundleIdentifier", Value::String(bundle.into())),
                ("isApplication", Value::Boolean(is_app)),
            ].into_iter().collect())
        };
        let owners = app_owners(&[
            process(12, "Browser", "/Applications/Browser.app/Browser", "test.browser", true),
            process(13, "Share", "/Applications/Browser.app/PlugIns/Share.appex/Share", "test.browser.share", false),
            process(24, "Share", "/Applications/Notes.app/PlugIns/Share.appex/Share", "test.notes.share", false),
            process(18, "WebContent", "/System/Library/WebKit.framework/WebContent", "", false),
        ]);
        let mut snapshot = Dictionary::new();
        for (pid, name) in [(12, "Browser"), (13, "Share"), (18, "WebContent"), (24, "Share")] {
            emit_process_row(Some(pid), &Value::Array(vec![Value::String(name.into())]), &["name"], &mut snapshot);
        }
        assert_eq!(attach_app_owners(&mut snapshot, &owners), 3);
        let group = |pid: &str| snapshot[pid].as_dictionary().unwrap().get("appGroupKey").and_then(Value::as_string);
        assert_eq!(group("12"), Some("bundle:test.browser"));
        assert_eq!(group("13"), group("12"));
        assert_ne!(group("24"), group("13"));
        assert_eq!(group("18"), None);

        let mut reused = Dictionary::new();
        emit_process_row(Some(13), &Value::Array(vec![Value::String("Unrelated".into())]), &["name"], &mut reused);
        assert_eq!(attach_app_owners(&mut reused, &owners), 0);
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn monitor_extras_open(adapter: *mut AdapterHandle, handshake: *mut RsdHandshakeHandle, interval: u32) -> *mut MonitorExtras {
    let adapter = unsafe { &mut (*adapter).0 };
    let handshake = unsafe { &mut (*handshake).0 };
    let result = run_sync_local(async {
        let updates = Arc::new(Mutex::new(Dictionary::new()));
        let mut tasks = Vec::new();
        let (gauge_target, target) = watch::channel((Vec::new(), 0));
        let battery_service = DiagnosticsRelayClient::connect_rsd(adapter, handshake);
        if let Ok(Ok(client)) = tokio::time::timeout(Duration::from_millis(800), battery_service).await {
            tasks.push(tokio::spawn(battery(client, updates.clone())));
        }
        let topology_service = DiagnosticsRelayClient::connect_rsd(adapter, handshake);
        if let Ok(Ok(client)) = tokio::time::timeout(Duration::from_millis(800), topology_service).await {
            tasks.push(tokio::spawn(cpu_registry(client, updates.clone())));
        }
        let disk_service = async {
            let mut server = RemoteServerClient::connect_rsd(adapter, handshake).await?;
            server.read_message(0).await?;
            Ok::<_, idevice::IdeviceError>(server)
        };
        if let Ok(Ok(server)) = tokio::time::timeout(Duration::from_secs(3), disk_service).await {
            tasks.push(tokio::spawn(disk(server, updates.clone(), interval.clamp(100, 5000), target)));
        } else if let Ok(mut values) = updates.lock() {
            values.insert("diskProbe".into(), Value::String("未能连接 Sysmontap 的 Instruments 通道".into()));
            values.insert("processProbe".into(), Value::String("无法启动进程采样".into()));
            values.insert("processes".into(), Value::Dictionary(Dictionary::new()));
        }
        MonitorExtras { updates, tasks, gauge_target }
    });
    Box::into_raw(Box::new(result))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn monitor_extras_track(extras: *mut MonitorExtras, pids: *const u32, count: usize, generation: u64) {
    if let Some(extras) = unsafe { extras.as_ref() } {
        let pids = if count == 0 { &[] } else { unsafe { std::slice::from_raw_parts(pids, count.min(12)) } };
        extras.gauge_target.send_if_modified(|current| {
            if current.1 == generation && current.0 == pids { return false; }
            *current = (pids.to_vec(), generation);
            true
        });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn monitor_extras_poll(extras: *mut MonitorExtras, bytes: *mut *mut u8, len: *mut usize) -> *mut IdeviceFfiError {
    let extras = unsafe { &*extras };
    let Ok(mut updates) = extras.updates.lock() else { return null_mut(); };
    if updates.is_empty() { return null_mut(); }
    let snapshot = std::mem::take(&mut *updates);
    drop(updates);
    output_plist(&Value::Dictionary(snapshot), bytes, len)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn monitor_extras_close(extras: *mut MonitorExtras) {
    if !extras.is_null() { drop(unsafe { Box::from_raw(extras) }); }
}
